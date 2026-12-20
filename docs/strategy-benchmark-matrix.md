# Strategy benchmark matrix — SleeveEA

What it does: makes the pyramid shape, exit profile and sizing rule
orthogonal, selectable inputs so strategy frameworks can be benchmarked
head-to-head inside the existing trend-episode design (bullish/bearish
window secrets or trend conditions, entry conditions, session gate,
hard episode budget 7.5%, peak-giveback halt 3%, daily-loss halt 4%,
aggregate open-risk / margin / free-margin / effective-leverage checks
on every order). None of those bounds move when a mode changes.

Goal, unchanged from the README and `docs/compounding-design.md`:
profitable trend episodes with bounded loss, judged per episode —
% profitable episodes, worst episode, max drawdown inside an episode,
expectancy after spread/commission/swap — not per-trade win rate.

Defaults reproduce the pre-benchmark EA exactly:
`pyramid_mode=current`, `exit_mode=current`,
`sizing_mode=anti_martingale` (the existing mild streak multiplier),
`rider_mode=false`.

## The three axes (80 combinations)

Pyramid shape (`InpPyramidMode`) — shares are of the planned stack risk
`pyramid_total_risk_percent` (default 2.25% of equity = 3 x the current
0.75%/entry, before the sizing multiplier), never of notional. First
tranche still requires trend/window + entry conditions; adds require
confirmation and pass every pre-order check, including the aggregate
open-risk cap against the episode budget. One stack per episode in the
pure modes; if the stack stops out, there are no orphan adds and no
re-entry until the episode ends.

| Value | Shape | Add confirmation |
|---|---|---|
| `current` | repeated pullback entries (core + scalps) | entry conditions |
| `decreasing_50_30_20` | 50/30/20 | +`pyramid_add_atr_step` ATR (default 1) from previous tranche |
| `equal_breakout` | 1/3, 1/3, 1/3 | closed bar beyond prior `channel_bars` swing high/low, price favourable vs previous tranche |
| `accelerating_probe` | 20/35/45 probe | +1 ATR, stack in floating profit, every stop ratcheted to breakeven or better |
| `hybrid` | 50/30/20 stack, then pullback scalp harvesting resumes | as decreasing |

Exit profile (`InpExitMode`) — non-current modes run with no fixed TP;
the reference target still drives the spread cost gate.

| Value | Behaviour |
|---|---|
| `current` | fixed TP (core 1R, scalp 1R), scalp half banked at 1R + breakeven, core breakeven + ATR trail |
| `shared_atr_trail` | no TP/partials; every tranche trails `InpTrailAtrMult` x ATR, breakeven floor after +1 ATR |
| `donchian_channel` | no TP; breakeven ratchet at 1R; whole stack exits on closed-bar close through the opposite `channel_bars` channel |
| `core_runner` | scale out half (non-core at 1R, core at 2R), remainder runs on breakeven-floored ATR trail |

Sizing rule (`InpSizingMode`) — a multiplier on base risk % (per entry,
or on the whole pyramid stack). Streaks count closed deals, partial
closes included.

| Value | Behaviour |
|---|---|
| `fixed` | 1x always |
| `anti_martingale` | current: +15%/win streak capped 1.6x, -20%/loss streak floored 0.5x |
| `anti_martingale_strong` | 1x -> 1.5x -> 2x on consecutive winners, reset to 1x after any loss |
| `fractional_kelly` | risk % = `kelly_fraction` (default 0.10) x (p - (1-p)/payoff), p=0.55, payoff=1.2R assumed in the EA, capped at 2x base risk |

Some combinations are deliberately revealing rather than promising —
e.g. `accelerating_probe` with `exit_mode=current` rarely adds, because
the core's breakeven/trail and its 1R take-profit arrive together, so
stops are seldom locked while the stack is open. That interaction is
part of what the matrix measures; check trade counts before ranking.

5 pyramid x 4 exit x 4 sizing = **80 feasible combinations**.
`benchmark_set=full` runs all 80 as separate matrix jobs (max 4 in
parallel). Rider mode is not crossed with the axes — it ignores them —
so it appears once, as a preset.

## Named presets (what a push runs)

`benchmark_set=presets`, and every push to the dedicated branch, runs
these 9 jobs. Each row is also reproducible manually with
`benchmark_set=single` plus the row's values.

| Job | pyramid_mode | exit_mode | sizing_mode | rider_mode | Framework |
|---|---|---|---|---|---|
| baseline | current | current | anti_martingale | false | current EA |
| decreasing-50-30-20 | decreasing_50_30_20 | shared_atr_trail | anti_martingale | false | 1 + volatility-scaled adds |
| equal-breakout | equal_breakout | donchian_channel | anti_martingale | false | 2 |
| accelerating-probe | accelerating_probe | shared_atr_trail | anti_martingale | false | 3 |
| core-runner | current | core_runner | anti_martingale | false | 4 |
| anti-martingale-strong | current | current | anti_martingale_strong | false | 6 |
| fractional-kelly | current | current | fractional_kelly | false | fractional Kelly |
| hybrid-core-runner | hybrid | core_runner | anti_martingale | false | 1 + 4 |
| rider-trailing-atr | current | current | anti_martingale | true | trailing-ATR trend riding |

## Configuration: one-time workflow paste, then config-only changes

The Muse GitHub App has no Workflows permission, so
`.github/workflows/mt5-backtest.yml` is pasted **once** by the repo
owner (or pushed by a setup with workflow scope) and then never needs
editing for daily changes. Everything that changes day to day lives in
ordinary code files Muse can push:

- `tools/benchmark-matrix.json` — the config (below).
- `tools/benchmark_matrix.py` — turns config into the job matrix and
  `[TesterInputs]` lines; the workflow just calls it.
- `MQL5/Experts/SleeveEA.mq5` — the EA itself.

Pushing any of these to `muse/access-check` auto-runs the presets.
Config-only changes (new preset, different dates) trigger the same
way; no workflow edit, no manual dispatch.

### Config schema (`tools/benchmark-matrix.json`)

```json
{
  "defaults": {
    "symbol": "AUDUSD", "start": "2024-01-01", "end": "2026-12-01",
    "deposit": 10000, "leverage": 40,
    "window_mode": "actual", "random_seed": 1,
    "evaluate_every_tick": true, "execution_delay_ms": 100,
    "commission_per_lot_side": 3.5,
    "swap_long_points": "auto", "swap_short_points": "auto"
  },
  "ea_inputs": { "InpPyramidTotalRiskPercent": 2.25 },
  "presets": [
    { "name": "baseline", "pyramid_mode": "current",
      "exit_mode": "current", "sizing_mode": "anti_martingale",
      "rider_mode": false }
  ],
  "full_axes": {
    "pyramid_mode": ["current", "hybrid"],
    "exit_mode": ["current", "core_runner"],
    "sizing_mode": ["fixed", "anti_martingale"]
  }
}
```

- `defaults` — used on push; manual dispatch inputs override them.
  Change symbol/dates/costs here for the automatic runs.
- `ea_inputs` — global EA tester-input overrides applied to every
  combination. Any `Inp*` scalar works, including inputs added to the
  EA later; no workflow change needed.
- `presets` — the named jobs a push runs. Each may carry its own
  `ea_inputs`, merged over the global ones. Add a preset by appending
  an object, e.g. a hotter hybrid:
  `{ "name": "hybrid-hot", "pyramid_mode": "hybrid",
     "exit_mode": "core_runner", "sizing_mode": "anti_martingale_strong",
     "rider_mode": false,
     "ea_inputs": { "InpPyramidTotalRiskPercent": 3.5,
                    "InpRiskPerEntryPercent": 1.0 } }`
- `full_axes` — the value lists `benchmark_set=full` crosses. Trim or
  extend them to change the full matrix size.

Overrides are validated before any job runs: keys must match
`Inp[A-Za-z0-9_]+`, values must be simple scalars, and condition
strings, bullish/bearish windows, the conditions-file path and
`InpEnableLiveTrading` are forbidden — secrets stay in GitHub secrets
and never enter the config, matrix or logs. Never put condition
strings or windows in the config file.

Manual dispatch still works as before: `benchmark_set=single` uses
the mode inputs plus the numeric dispatch inputs as EA overrides;
`presets`/`full` take combinations and EA inputs from the config,
while symbol/dates/costs dispatch inputs still override `defaults`.

## How runs trigger

**Automatic (no confirmation beyond the push itself).** Pushing to
`muse/access-check` — the dedicated Muse benchmark branch, originally
created to verify write access and reused here so the benchmark needs
no separate branch-creation write, and this flow never writes to `dev`
or any other branch — with changes under `MQL5/**`, `tools/**` (including
`tools/benchmark-matrix.json`) or `.github/workflows/mt5-backtest.yml`
runs the presets from the config file (9 as shipped).
Push requires write access to this repository, so fork PRs cannot
trigger secret-condition runs; there is no `pull_request` trigger.
Output stays aggregate-only, no artifacts, secrets never printed.
Push runs use the config `defaults`/`ea_inputs` (as shipped: symbol
AUDUSD, 2024-01-01 to 2026-12-01, deposit 10000, leverage 40,
evaluate every tick, execution delay 100 ms, commission 3.5/lot/side,
swap auto, pyramid total risk 2.25%, add step 1.0 ATR, channel 20
bars, Kelly fraction 0.10) with secret conditions and actual
bullish/bearish windows on. Docs-only
pushes do not run backtests. `mt5-compile` also runs on any push
touching `MQL5/**`, on any branch, as before.

**Manual.** `workflow_dispatch` (Actions tab, or `gh workflow run`)
with `benchmark_set=single` (default; the mode inputs below),
`presets`, or `full` (all 80 — explicit, slower, use sparingly).
Manual runs can change symbol, dates, deposit, leverage, window mode
and costs; those dispatch inputs override config `defaults` for every
job. The numeric benchmark inputs (pyramid total risk, add step,
channel bars, Kelly fraction) apply in `single` mode; in
`presets`/`full`, EA inputs come from the config file.

Exact mode input values are the table values above, e.g. one manual
combination: `benchmark_set=single`, `pyramid_mode=hybrid`,
`exit_mode=core_runner`, `sizing_mode=fixed`, `rider_mode=false`.

## Fairness rules

- Only the three mode axes vary inside a matrix. Symbol, dates,
  deposit, leverage, secret conditions, windows, tick model, spread,
  commission, swap, execution delay, session and numeric benchmark
  inputs are identical for every job.
- Every actual-window result needs its random baseline: re-run the same
  set with `window_mode=random` (same durations/directions, seeded
  random dates; try more than one `random_seed`). A mode that only
  wins on actual windows but also "wins" on random ones is measuring
  the window, not the strategy.
- Costs stay on (commission 3.5, delay 100 ms, swap auto) for verdicts;
  zero-cost runs are diagnostics only. Add a stress pass (wider delay /
  commission) before believing a winner.
- 80 combinations on one window is a multiple-comparisons trap: the
  best of 80 is expected to look good by chance. Pick candidates on
  in-sample windows, verdict on untouched out-of-sample windows /
  other pairs / other years, walk-forward. A few episodes cannot prove
  a ~99% profitable-episode rate.
- Fractional-Kelly inputs are assumed edge (p, payoff), not measured.
  Sensitivity to `kelly_fraction` is part of the test, not a tuning
  knob to maximise in-sample.

## Metrics and rejection rules

From each job's aggregate output (report summary + EA `STATS` line):
net profit after simulated commission, profit factor, expected payoff,
equity drawdown maximal, episodes and episodes won
(`episodesWon/episodes`), max drawdown, swap and commission drag,
trade count. Rank by, in order: % profitable episodes, worst-episode /
drawdown behaviour, expectancy after costs, then profit factor.
Per-trade win rate is reported last and decides nothing.

Reject a combination if any of these hold: it beats baseline only
before costs; it also beats baseline on random windows; its drawdown
or giveback behaviour is worse than baseline for no expectancy gain;
it wins in-sample and fails out-of-sample; or its edge depends on one
episode. Note the current aggregate output does not print worst-episode
or intra-episode drawdown directly — max drawdown and episodes-won are
the available proxies until episode-level stats are added.

## Explicit exclusions

- **5. FX options/futures spread ladder: not implemented.** This is a
  spot MT5 EA and tester; there is no options chain, expiry, theta or
  implied-volatility model to benchmark honestly. The defined-risk
  intent is proxied by the hard episode budget (max loss per trend
  call) plus stop-based tranche risk. A real spread ladder needs a
  separate options-capable backtest, not a fake mode here.
- **7. Multi-pair staggered relay: not simultaneous.** The tester runs
  one symbol per job. Approximate it by running the same preset set per
  symbol (manual dispatch, change `symbol`) and aggregating the
  per-symbol episode results afterwards; that measures each sleeve
  alone, not shared-margin interaction. Live multi-instance running
  would need a unique `InpMagic` per symbol and account-wide aggregate
  risk accounting across instances (the EA's open-risk cap is already
  account-wide, but episode budgets are per instance) — not claimed as
  tested here.
