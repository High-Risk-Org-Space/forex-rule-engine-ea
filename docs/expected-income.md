# Expected income — scenario model, not a forecast

What it does: converts assumptions (net return per trend episode, episodes
per year, capital) into annual income, so the design targets can be judged
in dollars. Nothing here is measured yet: the EA is not compiled or
backtested, so the honest prior for a common-strategy EA after costs is
zero or negative until out-of-sample evidence says otherwise.

## Episode compounding table (net of costs, before tax)

Annual return = (1 + net return per episode) ^ episodes per year − 1.

| Net / episode | 6 / yr | 12 / yr | 18 / yr | 24 / yr |
|---|---:|---:|---:|---:|
| 1% | 6.2% | 12.7% | 19.6% | 27.0% |
| 2% | 12.6% | 26.8% | 42.8% | 60.8% |
| 3% | 19.4% | 42.6% | 70.2% | 103.3% |
| 5% | 34.0% | 79.6% | 140.7% | 222.5% |

Episodes are shared-capital events across pairs, not per pair: four pairs
trending at once do not quadruple return, because the same balance and
episode budgets fund them and FX trends are correlated (USD leg).

## Losing episodes included

Winning episodes +3%, losing episodes −2% (the episode budget):

| Profitable episodes | 12 / yr | 24 / yr |
|---|---:|---:|
| 70% | 19.2% | 42.1% |
| 80% | 26.5% | 60.1% |
| 90% | 34.3% | 80.4% |
| 99% | 41.7% | 100.9% |

Note the shape: going from 90% to 99% profitable episodes adds far less
than going from 12 to 24 episodes, or from +2% to +3% per episode.
Frequency of good trends and harvest per trend matter more than squeezing
the last few percent of episode success — as long as losses stay capped.

## Per-trade cross-check

Risk 0.25% of equity per trade, expectancy after costs in R:

| Trades / yr | 0.05R | 0.10R | 0.15R | 0.20R |
|---|---:|---:|---:|---:|
| 250 | 3.1% | 6.4% | 9.7% | 13.2% |
| 500 | 6.3% | 13.1% | 20.4% | 28.2% |
| 1000 | 13.0% | 28.0% | 45.0% | 64.4% |

0.10–0.15R after costs, sustained out-of-sample, would already be a good
retail system. 0.20R+ sustained is exceptional and should be assumed to
be overfit or lucky until proven over years.

## Dollars

| Capital | 10% / yr | 25% / yr | 50% / yr |
|---|---:|---:|---:|
| $10,000 | $1,000 | $2,500 | $5,000 |
| $50,000 | $5,000 | $12,500 | $25,000 |
| $100,000 | $10,000 | $25,000 | $50,000 |

Income is capital × return; there is no version where a small account
safely pays a salary. Raising return by raising risk raises drawdown
roughly proportionally.

## Planning numbers to use until backtest evidence exists

- Base case for planning: **0%** (unproven edge, costs real).
- If out-of-sample backtest + demo forward test support an edge:
  plan on **10–25% per year** with **10–20% drawdowns**, and haircut
  backtest returns by at least half for live decay.
- 40%+ per year sustained would be an excellent outcome, not a baseline.
  100%+ sustained implies risk or luck that will eventually present
  its bill; treat any such backtest as suspect.

## What would change the estimate

Measured, in order: expectancy per trade after costs out-of-sample;
episodes per year and net % per episode; worst episode vs budget;
drawdown and recovery time; demo forward-test slippage vs backtest.
Then this table gets replaced by measured numbers with confidence
intervals, not point estimates.
