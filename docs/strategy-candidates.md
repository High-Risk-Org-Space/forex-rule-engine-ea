# Three common strategy families — candidate condition sets

What it does: three textbook condition sets expressed in the RuleEngineEA
grammar, ready to run head-to-head on the same data and costs once the
compile proof exists. These are public dummy candidates, not a tuned or
endorsed system, and none is a claim of profitability.

## Fairness rule (the part that decides the result)

The families must NOT share one exit profile. The prototype defaults
(SL 2.0×ATR, TP 1.0×ATR) need a 67% win rate just to break even before
costs, which structurally rigs the test against trend-following (which
wins ~35–45% with winners 2–3× losers) and flatters mean reversion.
Each family below carries its own SL/TP multipliers; risk % per trade,
pairs, data, spread/commission/swap, and leverage stay identical.

## 1. Trend + pullback (current dummy defaults)

- Trend long:  `H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0;H4:MACD(12,26,9).MAIN@1>0`
- Trend short: mirrored (`<0`)
- Entry long:  `M15:RSI(14).VALUE@1<35;M15:BOLL(20,2).PCTB@1<15`
- Entry short: `M15:RSI(14).VALUE@1>65;M15:BOLL(20,2).PCTB@1>85`
- Exit: SL 2.0×ATR, TP 1.5×ATR (breakeven win rate 57% before costs)
- Known failure mode: the "pullback" is the start of a reversal.

## 2. Trend breakout / momentum (approximation)

- Trend long/short: same H4 EMA + MACD filter as above
- Entry long:  `M15:BOLL(20,2).PCTB@1>90;M15:RSI(14).VALUE@1>60`
- Entry short: `M15:BOLL(20,2).PCTB@1<10;M15:RSI(14).VALUE@1<40`
- Exit: SL 1.5×ATR, TP 3.0×ATR (breakeven win rate 33% before costs)
- Caveat: true Donchian breakout (close beyond N-bar high/low) is not in
  the v0 grammar; Bollinger %B + RSI is a momentum proxy, not the same
  signal. Adding a `DONCHIAN(n).CLOSE_MINUS_HIGH_PIPS` field is a small
  engine extension if this family is taken seriously.
- Known failure mode: bleeds in ranging markets; needs the big trends.

## 3. Range mean reversion (no-trend regime)

- "Trend" group (both directions, = no trend):
  `H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>-30;H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1<30`
  (AND grammar supports the two-sided band; threshold is pair-dependent
  and must be scaled per pair, e.g. by ATR, before real use.)
- Entry long:  `M15:BOLL(20,2).PCTB@1<10;M15:RSI(14).VALUE@1<30`
- Entry short: `M15:BOLL(20,2).PCTB@1>90;M15:RSI(14).VALUE@1>70`
- Exit: SL 2.0×ATR, TP 1.0×ATR (breakeven win rate 67% before costs —
  this family lives or dies on whether its win rate clears that after
  spread, which is exactly what the test measures)
- Known failure mode: tail loss when the range breaks into a trend.

## Test matrix (identical for all three)

- Pairs: EURUSD, GBPUSD, USDJPY, AUDUSD
- Data: Dukascopy bid/ask ticks as MT5 custom symbols, `Model=4`,
  timestamps converted UTC → broker server time
- Costs: tick spread from data + commission/swap in symbol spec;
  stress pass with widened spread and execution delay
- Leverage 1:30 (ASIC major-pair cap), risk 0.5% per trade
- Split: in-sample for any parameter choice, untouched out-of-sample
  for the verdict; report expectancy after costs, profit factor, max
  drawdown, worst trade, longest losing streak — win rate last
- A family that only survives in-sample, or only before costs, is rejected

## Status

Prepared 2026-12-19. Not compiled or backtested yet; the compile proof
(public generic engine vs private repo) is still the gating decision.
Real condition sets stay out of any public repo — secret-injected only.
