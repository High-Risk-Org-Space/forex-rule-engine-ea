#!/usr/bin/env python3
"""Config-driven benchmark matrix for the mt5-backtest workflow.

The workflow file is pasted once and then never edited for daily
changes: presets, defaults, full-matrix axes and EA input overrides
live in tools/benchmark-matrix.json, and this script turns that config
into (a) the GitHub Actions job matrix and (b) MT5 [TesterInputs]
lines. Both are ordinary code files, editable without the Workflows
permission.

Subcommands:
  matrix         --config PATH --event push|workflow_dispatch
                 --benchmark-set single|presets|full
                 [--single-pyramid/--single-exit/--single-sizing/
                  --single-rider/--single-ea-inputs-json]
                 Writes matrix=<json> and defaults=<json> to
                 $GITHUB_OUTPUT (or stdout when unset).
  tester-inputs  --base-json JSON --override-json JSON
                 Prints validated Key=Value lines; overrides win.

Safety: EA input overrides may only set Inp* scalar values. Condition
strings, bias windows, the conditions-file path and live-trading are
forbidden keys: secrets never enter the config, matrix or logs, and
live trading stays off in the tester.
"""

import argparse
import json
import os
import re
import sys

PYRAMID_MODES = ["current", "decreasing_50_30_20", "equal_breakout",
                 "accelerating_probe", "hybrid"]
EXIT_MODES = ["current", "shared_atr_trail", "donchian_channel",
              "core_runner"]
SIZING_MODES = ["fixed", "anti_martingale", "anti_martingale_strong",
                "fractional_kelly", "aggressive_ladder"]

DEFAULT_KEYS = {
    "symbol": str, "start": str, "end": str, "deposit": (int, float),
    "leverage": (int, float), "window_mode": str,
    "random_seed": (int, float), "evaluate_every_tick": bool,
    "execution_delay_ms": (int, float),
    "commission_per_lot_side": (int, float),
    "swap_long_points": (str, int, float),
    "swap_short_points": (str, int, float),
}

FORBIDDEN_INPUTS = {
    "InpTrendLong", "InpTrendShort", "InpEntryLong", "InpEntryShort",
    "InpBullishWindows", "InpBearishWindows", "InpConditionsFile",
    "InpEnableLiveTrading",
}
INPUT_KEY_RE = re.compile(r"^Inp[A-Za-z0-9_]+$")
# Simple scalars only: no ini section/key injection, no condition syntax.
INPUT_VALUE_RE = re.compile(r"^[A-Za-z0-9_.:+\-/ ]*$")
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.\-]*$")


def fail(msg):
    print(f"ERROR: benchmark config: {msg}", file=sys.stderr)
    sys.exit(1)


def validate_ea_inputs(inputs, where):
    if inputs is None:
        return {}
    if not isinstance(inputs, dict):
        fail(f"{where}: ea_inputs must be an object")
    for key, value in inputs.items():
        if not INPUT_KEY_RE.match(key):
            fail(f"{where}: invalid EA input name {key!r}")
        if key in FORBIDDEN_INPUTS:
            fail(f"{where}: {key} may not be set from benchmark config "
                 "(secrets/live-trading stay out of config)")
        if isinstance(value, bool) or isinstance(value, (int, float)):
            continue
        if isinstance(value, str) and INPUT_VALUE_RE.match(value):
            continue
        fail(f"{where}: {key} must be a simple scalar, got {value!r}")
    return dict(inputs)


def validate_modes(combo, where):
    for field, allowed in (("pyramid_mode", PYRAMID_MODES),
                           ("exit_mode", EXIT_MODES),
                           ("sizing_mode", SIZING_MODES)):
        if combo.get(field) not in allowed:
            fail(f"{where}: {field} must be one of {allowed}, "
                 f"got {combo.get(field)!r}")
    if not isinstance(combo.get("rider_mode", False), bool):
        fail(f"{where}: rider_mode must be true/false")


def load_config(path):
    try:
        with open(path, encoding="utf-8") as fh:
            cfg = json.load(fh)
    except (OSError, json.JSONDecodeError) as exc:
        fail(f"cannot read {path}: {exc}")
    defaults = cfg.get("defaults")
    if not isinstance(defaults, dict):
        fail("defaults must be an object")
    for key, types in DEFAULT_KEYS.items():
        if key not in defaults:
            fail(f"defaults.{key} is required")
        value = defaults[key]
        # bool is a subclass of int; keep numeric defaults truly numeric.
        if isinstance(value, bool) != (types is bool) or \
                not isinstance(value, types):
            fail(f"defaults.{key} has the wrong type: {value!r}")
    if defaults["window_mode"] not in ("actual", "random"):
        fail("defaults.window_mode must be actual or random")
    global_inputs = validate_ea_inputs(cfg.get("ea_inputs", {}), "ea_inputs")
    presets = cfg.get("presets")
    if not isinstance(presets, list) or not presets:
        fail("presets must be a non-empty list")
    seen = set()
    for preset in presets:
        name = preset.get("name", "")
        if not NAME_RE.match(name):
            fail(f"preset name {name!r} is invalid")
        if name in seen:
            fail(f"duplicate preset name {name!r}")
        seen.add(name)
        expert = preset.get("expert", "SleeveEA")
        if expert not in ("SleeveEA", "HourlyReaEA"):
            fail(f"preset {name}: expert must be SleeveEA or HourlyReaEA")
        if expert == "SleeveEA":
            validate_modes(preset, f"preset {name}")
        validate_ea_inputs(preset.get("ea_inputs", {}), f"preset {name}")
    axes = cfg.get("full_axes", {})
    for field, allowed in (("pyramid_mode", PYRAMID_MODES),
                           ("exit_mode", EXIT_MODES),
                           ("sizing_mode", SIZING_MODES)):
        values = axes.get(field)
        if not isinstance(values, list) or not values or \
                any(v not in allowed for v in values):
            fail(f"full_axes.{field} must be a non-empty subset of {allowed}")
    return cfg, defaults, global_inputs


def make_combo(name, pyramid, exit_, sizing, rider, ea_inputs,
               expert="SleeveEA"):
    return {"name": name, "expert": expert, "pyramid_mode": pyramid,
            "exit_mode": exit_, "sizing_mode": sizing,
            "rider_mode": bool(rider), "ea_inputs": ea_inputs}


def cmd_matrix(args):
    cfg, defaults, global_inputs = load_config(args.config)
    bench_set = args.benchmark_set or "presets"
    if args.event == "push":
        bench_set = "presets"
    if bench_set == "full":
        axes = cfg["full_axes"]
        combos = [make_combo(f"{p}__{e}__{s}", p, e, s, False,
                             dict(global_inputs))
                  for p in axes["pyramid_mode"]
                  for e in axes["exit_mode"]
                  for s in axes["sizing_mode"]]
    elif bench_set in ("presets", "mr", "aggressive", "bias", "bias-buy", "bias-sell"):
        combos = []
        for preset in cfg["presets"]:
            expert = preset.get("expert", "SleeveEA")
            if bench_set == "mr" and expert != "HourlyReaEA":
                continue
            if bench_set == "aggressive" and \
               preset.get("sizing_mode") != "aggressive_ladder":
                continue
            if bench_set == "bias" and not preset.get("bias_call"):
                continue
            if bench_set in ("bias-buy", "bias-sell") and \
               preset.get("bias_call") != bench_set[5:]:
                continue
            # Global ea_inputs are SleeveEA inputs; other experts take
            # only their own preset ea_inputs.
            merged = dict(global_inputs) if expert == "SleeveEA" else {}
            merged.update(preset.get("ea_inputs", {}))
            combos.append(make_combo(
                preset["name"], preset.get("pyramid_mode", "current"),
                preset.get("exit_mode", "current"),
                preset.get("sizing_mode", "fixed"),
                preset.get("rider_mode", False), merged, expert))
    elif bench_set == "single":
        single = {"pyramid_mode": args.single_pyramid,
                  "exit_mode": args.single_exit,
                  "sizing_mode": args.single_sizing,
                  "rider_mode": args.single_rider == "true"}
        validate_modes(single, "single dispatch")
        try:
            dispatch_inputs = json.loads(args.single_ea_inputs_json or "{}")
        except json.JSONDecodeError as exc:
            fail(f"single ea inputs json invalid: {exc}")
        merged = dict(global_inputs)
        merged.update(validate_ea_inputs(dispatch_inputs, "single dispatch"))
        combos = [make_combo("single", single["pyramid_mode"],
                             single["exit_mode"], single["sizing_mode"],
                             single["rider_mode"], merged)]
    else:
        fail(f"benchmark_set must be single/presets/full/mr/aggressive/bias/bias-buy/bias-sell, got {bench_set!r}")
    print(f"benchmark_set={bench_set} combinations={len(combos)}")
    lines = ["matrix=" + json.dumps({"include": combos}),
             "defaults=" + json.dumps(defaults)]
    out_path = os.environ.get("GITHUB_OUTPUT")
    if out_path:
        with open(out_path, "a", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
    else:
        print("\n".join(lines))


def format_value(value):
    if isinstance(value, bool):
        return "true" if value else "false"
    return str(value)


def cmd_tester_inputs(args):
    try:
        base = json.loads(args.base_json or "{}")
        override = json.loads(args.override_json or "{}")
    except json.JSONDecodeError as exc:
        fail(f"tester inputs json invalid: {exc}")
    if not isinstance(base, dict):
        fail("base tester inputs must be an object")
    merged = dict(base)
    merged.update(validate_ea_inputs(override, "combo overrides"))
    for key in sorted(merged):
        if not INPUT_KEY_RE.match(key):
            fail(f"invalid tester input name {key!r}")
        value = merged[key]
        if isinstance(value, str) and not INPUT_VALUE_RE.match(value):
            fail(f"tester input {key} is not a simple scalar")
        print(f"{key}={format_value(value)}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    p_matrix = sub.add_parser("matrix")
    p_matrix.add_argument("--config", default="tools/benchmark-matrix.json")
    p_matrix.add_argument("--event", default="push")
    p_matrix.add_argument("--benchmark-set", default="presets")
    p_matrix.add_argument("--single-pyramid", default="current")
    p_matrix.add_argument("--single-exit", default="current")
    p_matrix.add_argument("--single-sizing", default="anti_martingale")
    p_matrix.add_argument("--single-rider", default="false")
    p_matrix.add_argument("--single-ea-inputs-json", default="{}")
    p_matrix.set_defaults(func=cmd_matrix)
    p_inputs = sub.add_parser("tester-inputs")
    p_inputs.add_argument("--base-json", default="{}")
    p_inputs.add_argument("--override-json", default="{}")
    p_inputs.set_defaults(func=cmd_tester_inputs)
    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
