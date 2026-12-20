# RuleEngineEA (prototype)

What it does: a generic MT5 Expert Advisor that trades from condition strings
passed as inputs — for example a long-term trend group on H4 and an entry
timing group on M15. The engine is public-safe; a real condition set is
supplied outside the repository (local inputs, or a CI secret at test time)
and is never printed, logged, cached, or uploaded as an artifact.

Default inputs are a dummy textbook example (H4 trend filter + M15 pullback),
not a tuned or endorsed strategy. Live trading is off by default
(`InpEnableLiveTrading=false`); the Strategy Tester is always allowed.

## Objective: profitable trend episodes, bounded loss

The target is NOT a 99% per-trade win rate. It is: when the long-term trend
is correctly determined (by an ex-ante rule, not hindsight), the strategy
should come out profitable over that trend episode ~99% of the time, across
a small number of such episodes, with almost no risk of losing the account.

Mechanism: a persistent trend offers many pullback entries. Individual
entries may stop out; while the trend state remains valid, later entries
can recover them. Per-episode success can therefore be far higher than
per-trade win rate — provided attempts are capped and correlated failure
(the "pullback" is actually the reversal) is cut by a hard episode budget.

Design consequences:

- Trend state machine (flat / long-trend / short-trend) with explicit
  invalidation, separate from entry timing.
- Hard risk budget per episode (e.g. 2% of balance) and per entry
  (e.g. 0.25–0.5%); max attempts per episode; no unbounded averaging.
- Low effective leverage and a margin buffer, so ruin is excluded by
  construction rather than by forecast accuracy. Residual gap/broker risk
  cannot be reduced to literal zero.
- Judged per episode, in order: % profitable episodes, worst episode,
  max equity drawdown inside an episode, expectancy after spread,
  commission and swap, then per-trade win rate last.
- Statistical honesty: a few episodes cannot prove a 99% rate. Proof needs
  many episodes across pairs/years, walk-forward, with the trend rule
  fixed in advance.

## Grammar (v0, AND only)

```text
TF:INDICATOR(params).FIELD@shift OP value ; ...
H4:MACD(12,26,9).MAIN@1>0
M15:BOLL(20,2).PCTB@1<15
M15:RSI(14).VALUE@1<35
H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0
```

- Timeframes: M1 M5 M15 M30 H1 H4 D1. `@shift` defaults to 1 (closed bar).
- Indicators: MACD (MAIN/SIGNAL/HIST), BOLL (PCTB 0–100/UPPER/LOWER/MID),
  RSI (VALUE), EMA (CLOSE_MINUS_EMA_PIPS), ATR (VALUE_PIPS).
- Groups: trend long/short, entry long/short. One position at a time,
  ATR-based SL/TP, risk-% position sizing, max-spread filter.

## Build / test plan

1. CI compile gate on `windows-latest`: silent-install MT5 from MetaQuotes,
   verify the installer signature, compile with MetaEditor64, fail unless
   the log says `Result: 0 errors`. No artifacts uploaded.
2. Backtest: Dukascopy bid/ask ticks imported as an MT5 custom symbol,
   `Model=4` (every tick based on real ticks), commission/swap set in the
   symbol spec, account leverage 1:40 as margin capacity only (effective
   leverage set by the episode budget, not the account ceiling),
   timestamps converted from UTC to broker server time.
3. Secret condition sets are injected only for manual test runs; logs show
   aggregate metrics only. No condition strings, hashes, reports, trade
   lists, `.set` files, or secret-derived caches leave the runner.
4. Forward test on a broker demo outside GitHub Actions before any live use.

## Status

Prototype v0. Not yet compiled in MetaEditor or backtested; that proof is
the next step. Nothing here is financial advice or a claim of profitability.

## SleeveEA v1 (aggressive side sleeve)

`MQL5/Experts/SleeveEA.mq5` implements the episode-based compounder:
trend state machine with invalidation, core runner (2xATR stop, 3R target,
breakeven + ATR trail) plus scalp tranches (1.5xATR stop, 1R target, half
banked at 1R), fixed-fractional sizing on current equity (0.75%/entry
default) with anti-martingale streak multiplier, hard episode budget
(7.5% of sleeve), peak giveback halt (3%), daily loss halt (4%), attempt /
concurrency / entries-per-day caps, session and cost gates, and pre-order
checks (aggregate open risk, OrderCalcMargin, OrderCheck, margin-use cap,
free-margin buffer, effective-leverage cap ~5x). Live trading off by
default. Intended for an isolated sleeve account; main book shares no
margin with it. Design rationale: `docs/compounding-design.md`;
income scenarios: `docs/expected-income.md`.

Strategy benchmark: pyramid shape (current / 50-30-20 / equal breakout /
accelerating probe / hybrid), exit profile (current / shared ATR trail /
Donchian channel / core+runner) and sizing rule (fixed / anti-martingale /
strong anti-martingale / fractional Kelly) are orthogonal inputs —
80 combinations, defaults unchanged. Pushing to the dedicated
`muse/access-check` branch (dedicated Muse benchmark branch) runs the 9 named presets automatically;
`benchmark_set=full` dispatch runs all 80. Presets, defaults and EA
input overrides live in `tools/benchmark-matrix.json` (config-driven
workflow: pasted once, then daily changes are config/EA edits only).
Matrix, fairness rules and
exclusions (options ladder, simultaneous multi-pair relay):
`docs/strategy-benchmark-matrix.md`.
