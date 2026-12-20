# Backtest harness and secret condition injection

What it does: runs SleeveEA in the MT5 Strategy Tester on Dukascopy
bid/ask ticks (Model=4, every tick based on real ticks) inside GitHub
Actions, with either dummy conditions or a real condition set injected
from GitHub secrets. Logs show aggregate metrics only.

## Pipeline

1. `tools/fetch_histdata.py` downloads HistData monthly bid/ask tick
   zips (warmup + tester period; Dukascopy hourly feed throttles GitHub
   runner IPs with mass 503s, its fetcher is kept as fallback), converts
   EST to broker server time, writes `ticks.csv`, M1 `bars.csv`, and
   `meta.json` with tick count and SHA-256.
2. MT5 is installed from the signature-verified MetaQuotes installer,
   portable layout, EAs and import script compiled with MetaEditor.
3. `MQL5/Scripts/ImportDukascopy.mq5` creates `<SYMBOL>_DUKA` as a custom
   symbol (contract 100000, volume 0.01–50 step 0.01, floating spread,
   swap in points) and imports bars then ticks.
4. `tools/make_conditions_file.py` writes `conditions.txt` (dummy or
   secret) into `MQL5/Files` and Common/Files. SleeveEA reads it via
   `InpConditionsFile`; values are never printed.
5. Tester runs headless via `tester.ini` (`[TesterInputs]` inline),
   leverage configurable (default 40 to match the sleeve account).
6. `tools/parse_report.py` prints aggregate metrics only. No artifacts,
   no cache, report and conditions file deleted at the end.

## Secret setup (one time, repo Settings → Secrets → Actions)

- `EA_TREND_LONG`
- `EA_TREND_SHORT`
- `EA_ENTRY_LONG`
- `EA_ENTRY_SHORT`

Each value is one condition string, e.g.
`H4:MACD(12,26,9).MAIN@1>0;H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0`.
Keep the private master copy outside GitHub (secrets are write-only:
no read-back, no diff, no history).

Then run the `mt5-backtest` workflow manually with
`use_secret_conditions=true`. The workflow is `workflow_dispatch` only,
so fork pull requests cannot trigger it and never receive secrets.

Leak controls: each condition segment is registered with `::add-mask::`;
conditions, hashes, reports, trade lists, and `.set` files are never
uploaded or cached; the scrub step deletes conditions/report/ini even on
failure. Aggregate metrics in public logs still reveal performance —
treat that as accepted exposure, or run secret tests in a private fork.

## Demo account requirement (verified 2026-12-19)

The tester refuses to start without a specified account
("tester not started because the account is not specified"), even for
custom symbols. Set three more repo secrets from any MT5 demo account
(e.g. MetaQuotes-Demo, created in the terminal via File → Open an
Account): `MT5_DEMO_LOGIN`, `MT5_DEMO_PASSWORD`, `MT5_DEMO_SERVER`.
The workflow writes them into the runner-only tester.ini and deletes
it afterwards; they are never printed or uploaded.

Verified end-to-end 2026-12-20 with a MetaQuotes-Demo account in
MT5_DEMO_* secrets (dummy conditions, EURUSD, deposit 10000, 40:1):
2024-01-08..15 final balance 9918.28 (484,573 ticks, 6 deals);
2024-01-08..04-08 final balance 10029.54 (5,222,024 ticks, 30 deals).
MT5 generates no report file in this setup, so aggregates come from
the tester journal (final balance, ticks, deal count only).
TesterInputs string values must be plain (`InpConditionsFile=conditions.txt`);
the `||` optimisation format is passed literally and breaks file open.

## Known limitations

- Commission is not modelled yet (custom-symbol commission property not
  set); spread is real tick spread, swap is placeholder points
  (-5 long / +1 short). Set real broker values before trusting results.
- Dukascopy feed is not the eventual broker feed; spreads/fills differ.
- One symbol per run; multi-pair portfolio testing is future work.
- Server-time conversion uses the US DST rule; verify against the
  actual broker clock before session-filter conclusions.

## Directional bias windows (rise/fall dates)

Professional terms: **bullish** （看涨） and **bearish** （看跌） windows.
Optional secrets:

- `EA_BULLISH_WINDOWS=2000-01-26..2000-02-02,2001-06-30..2001-07-02`
- `EA_BEARISH_WINDOWS=...` (same format)

Comma-separated inclusive date ranges (server time); a single date is
a one-day window. When either list is set, windows are the
authoritative trend regime: long episodes only inside bullish
windows, short only inside bearish, flat outside, open episode closes
when its window ends, overlapping bullish+bearish = stand aside.
Entry conditions still time entries; trend condition secrets become
optional. Each range is masked individually, same leak controls as
conditions. Note: windows encode hindsight if the dates were chosen
knowing outcomes — valid for testing execution/compounding given a
correct call, not as evidence the call can be made in advance.
