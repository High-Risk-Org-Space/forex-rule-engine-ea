# Compound-heavy trend harvesting — design

What it does: inside a confirmed long-term trend episode, take many small
trend-direction trades (pullback entries on M5/M15), bank partial profits
frequently, and let position size grow with equity so profits compound
within the episode and across episodes. Loss stays bounded by a hard
episode budget; compounding never overrides the budget.

## The compounding engine

1. **Fixed-fractional sizing.** Every entry risks a fixed % of *current*
   equity (starting point 0.25%), so size grows automatically as the
   episode profits and shrinks after losses. This is the compounding.
2. **Anti-martingale adds.** Size steps up only on confirmation: trend
   strength rising, or the previous tranche in profit with stop moved to
   breakeven/locked. Never size up to recover a loss.
3. **Profit-funded pyramiding.** Additional tranches are funded from
   realised episode profit ("house money") first; initial capital at risk
   in an episode never exceeds the episode budget.
4. **Recycle, don't hold everything.** Partial take-profit (e.g. 50% at
   1R), remainder trails. Freed margin + banked profit fund the next
   pullback entry. Many small realised wins > one large unrealised hope.
5. **Re-entry while trend state is valid.** A stopped-out entry is not the
   end of the episode; the next pullback is a new attempt, until the
   attempt cap, episode budget, or trend invalidation stops it.

## Hard bounds (what keeps "almost no risk of losing everything" true)

- Episode risk budget: max loss per trend call, e.g. 2% of balance at
  episode start. Peak-to-trough halt inside the episode, e.g. give back
  at most 1% from episode peak equity, then flat until a new trend state.
- Max concurrent exposure and margin cap (e.g. margin use <= 20%);
  aggregate open risk across all tranches counts against the budget —
  50 small trades in one trend are one correlated bet, not diversification.
- Max attempts per episode and max trades per day; cooldown after
  consecutive losses; size steps *down* after losses, up only after wins.
- Cost gate: no entry unless expected target >= ~4x round-trip cost
  (spread + commission); spread cap as a fraction of ATR; session filter
  (London/New York) so "constant" does not mean trading dead hours.
- Trend invalidation closes everything and ends the episode, regardless
  of unrealised profit. No averaging into a broken trend.

## Why frequency helps only if edge survives costs

Compounding multiplies whatever expectancy exists, including negative.
Illustrative only: risking 0.25% per trade, 55% wins at +1.2R vs -1R
losses gives +0.21R/trade expectancy before costs, about +0.05% equity
per trade; 20 such trades in an episode is roughly +1% before costs,
and size grows as equity grows. If spread/commission eat 0.1R per trade,
half the edge is gone; at 0.21R of costs, frequency just compounds
losses faster. Hence the cost gate and the stress pass in backtests.

Sizing note: textbook Kelly for the numbers above would suggest risking
far more per trade, but that assumes independent trades and a known edge.
Trades inside one trend are correlated and the edge is estimated, so
0.25–0.5% per entry with an episode cap is the sane starting range;
raise only on out-of-sample evidence.

## Metrics that decide

Per episode: net % return, % profitable episodes, worst episode,
peak-to-trough drawdown inside episode, trades per episode, cost drag
(total spread+commission as % of gross profit), margin peak.
Account level: equity curve smoothness, max drawdown, recovery time.
A version that compounds gross profit but gives it back in costs or in
one reversal episode is rejected.

## Status

Design only, 2026-12-19. Not implemented in RuleEngineEA v0 (single
position, fixed risk %). Implementation is the episode-based v1:
trend state machine + tranche manager + episode budget + compounding
sizer, then compile proof and backtest.

## Capture math: why income looks low even when the trend call is right

Episode return = trend move x capture fraction x effective leverage.
A strong FX trend episode might move 3-6% over weeks; entries are late,
exits give some back, pullbacks stop some tranches, so capturing 30-50%
of the move is realistic. At 0.5-1x effective leverage (what a 2% episode
budget with a ~1-2% invalidation distance implies), that is roughly
+0.5% to +3% of account per episode. The constraint is not direction;
it is position size versus the path: pullbacks inside a correct trend
routinely retrace 1-2%, so leverage multiplies drawdown exactly as it
multiplies capture. ASIC 30:1 is a margin ceiling, not a usable size.

Design improvement: core + scalp overlay. Small constant trades with
small targets under-capture a big trend because they keep closing.
Keep a core trend position (trailing stop, held for the episode) for
capture, and run the small compounding tranches around it for harvest.
Pyramid the core only from locked profit.

Aggressive variant (explicit trade-off, not the default): episode budget
5%, risk 0.5-1% per entry, effective leverage 2-3x. That can plausibly
target 40-80%/yr if the edge is real, with 25-40% drawdowns and a ruin
risk that is no longer "almost none". Return, drawdown, and ruin risk
move together; there is no free multiplier.

## Leverage: 40:1 is margin capacity, not position size

Account leverage 40:1 (noted 2026-12-19) means margin required is 2.5% of
notional. It does not set risk. Effective leverage (notional / equity) is
chosen by the episode budget: budget 2% with invalidation 1% away implies
~2x effective, using ~5% of equity as margin at 40:1. Using the full 40x
would lose 20% of account on a routine 0.5% pullback, 40% on 1%, and be
wiped out by a 2.5% adverse move (margin call earlier). Leverage raises
the ceiling on size; the survival constraint sets the actual size.
Note: ASIC retail caps are 30:1 major FX / 20:1 minor and gold, so a
40:1 account implies professional classification or a non-ASIC entity,
with the counterparty/protection differences that carries.

## MT5 leverage handling: accurate calculator, no judgement

MT5 correctly computes margin, free margin, margin level, contract size,
tick value, currency conversion, and broker-set margin-call/stop-out
levels, and the Strategy Tester simulates them if account leverage and
custom-symbol margin settings are configured to match the broker.
MT5 does NOT size positions by risk, cap effective leverage, aggregate
correlated tranches, enforce an episode budget, or stop an EA opening a
ruinous position while margin allows it. Stop-out is a broker liquidation
rule, not protection; negative-balance protection is a broker/regulatory
feature, not an MT5 guarantee.

Therefore v1 must check before every order: risk-based lots from stop
distance; OrderCalcMargin / OrderCheck; aggregate open risk and notional
across all positions and pending orders (all pairs, same magic and
account-wide); max effective leverage; max margin-use % of equity;
free-margin buffer after the order; volume min/max/step; stops/freeze
levels; hedging vs netting mode. Any check fails => no order, log reason.
v0 currently does risk-based lots and volume normalisation only.

## Portfolio role: aggressive side sleeve, main book untouched

Context (2026-12-19): steady long-term profit already comes from long
orders settling quarterly/biannually. This EA is a side sleeve whose job
is rapid, exponential compounding from a correct trend call while the main
book settles. That changes the risk profile legitimately: the sleeve may
run hotter than a standalone account because ruin is defined at sleeve
level, not portfolio level — provided isolation is real.

Structure:
- Separate account/subaccount for the sleeve. No shared margin with the
  main book, so sleeve stop-out can never touch long orders.
- Sleeve funded as a fixed % of total capital (starting point 5-15%) or
  from main-book profits. Refills only on a schedule (e.g. quarterly,
  from realised main profit), never ad-hoc after losses. Profit sweeps:
  above a sleeve cap (e.g. 25% of total), excess moves to the main book,
  locking exponential gains into the steady base.
- Inside the sleeve, aggressive-but-bounded parameters: episode budget
  5-10% of sleeve, risk 0.5-1% per entry, max effective leverage ~5x,
  core runner + scalp tranches, geometric pyramiding funded by locked
  profit, peak-to-trough giveback halt per episode. Sleeve drawdowns of
  25-40% must be tolerable without intervention; if not, size down.
- Exponential means reinvest everything inside the sleeve until the cap;
  growth rate = edge x frequency x sizing fraction. The same exponent
  applies to losses, hence episode budget and giveback halt stay hard.

Illustrative: sleeve 10% of capital compounding at 50%/yr while main book
grows 8%/yr takes total capital 100 -> ~112 in year 1, ~147 by year 3
(sleeve share ~23%), ~212 by year 5 (sleeve ~36%, sweeps would have
triggered). At 25%/yr sleeve growth: ~110 / ~133 / ~163. These are
arithmetic illustrations, not forecasts; edge still unproven.
