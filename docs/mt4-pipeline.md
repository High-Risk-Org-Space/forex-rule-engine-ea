# MT4 backtest pipeline prototype

Runs the original `Hourly_Rea.mq4` (unmodified) in a real MT4 Strategy
Tester on GitHub Actions `windows-latest`.

## Route

1. **Data** — `tools/fetch_dukascopy.py` (existing repo script) fetches
   Dukascopy hourly ticks for warmup (30d) + window. HistData has no
   Dec 2026 monthly zip yet; Dukascopy publishes hourly with a short lag.
2. **Convert** — `tools/mt4/ticks_to_mt4.py` builds version-401 `.hst`
   bid-bar history for M1/M5/M15/M30/H1/H4/D1 and reports the median
   Dukascopy spread in points. An experimental real-tick `.fxt` writer
   (v405, 728-byte header, 56-byte tick records) is included behind
   `--fxt` but is not the default route.
3. **Install** — download `mt4oldsetup.exe` from MetaQuotes' CDN (the
   URL in MetaQuotes' official `mt4ubuntu.sh`; the plain `mt4setup.exe`
   now delivers MT5), verify the Authenticode signature is MetaQuotes,
   silent-install with `/auto /path:"C:\MT4"`, first-run portable to
   unpack the `MQL4` tree. The job fails loudly if `metaeditor.exe`
   (32-bit, MT4) is absent, i.e. the installer delivered MT5.
4. **Compile** — `metaeditor.exe /compile:... /inc:C:\MT4\MQL4 /log:...`,
   require `Hourly_Rea.ex4` to exist.
5. **History placement** — `.hst` files go into every existing
   `history\<server>\` folder plus `history\default` and, if set,
   `history\<MT4_DEMO_SERVER>\`. Stale tester `.fxt` cache is deleted.
6. **Tester** — `tools/mt4/make_tester_config.py` writes the startup
   config (`TestExpert/TestSymbol/TestPeriod=H1/TestModel=0/
   TestSpread/TestFromDate/TestToDate/TestReport/
   TestShutdownTerminal`), the EA `.set` inputs (sell, Trade_Factor=60
   — MT4 timeframe constants are minutes — BB 2.0, max 6 orders,
   spacing 0, EOW/stale off) and a tester `.ini` with deposit 10000.
   Run `terminal.exe /portable config\mt4-test.ini`, wait ≤20 min.
7. **Report** — `tools/mt4/parse_mt4_report.py` parses `mt4-report.htm`
   into one aggregate JSON line and fails if the initial deposit is
   not the expected 10000. No artifacts are uploaded.

## Data fidelity (honest limits)

- MT4 history is bid bars. Every-tick model **generates** ticks inside
  M1 bars; it is not real-tick replay like the MT5 pipeline. Entry
  triggers that depend on the intra-minute path (Bid touching the
  current H1 lower/upper band) can fire at modelled prices/times that
  never printed, bounded by the real M1 OHLC.
- Spread is one fixed number for the whole run (median Dukascopy
  spread by default). No variable spread, no commission unless the
  demo account's symbol settings impose one, swap from account symbol
  settings.
- H1/M15 indicator bars are real (built from Dukascopy bid ticks,
  broker-server-time aligned by the existing fetch script), so MACD /
  Bollinger values on closed bars should match a live MT4 chart on the
  same feed; the current-bar band still moves with modelled ticks.
- The `.fxt` route would replay real bid ticks, but MT4 regenerates
  FXT on Start (the Tickstory read-only trick is fragile), the header
  must carry the account's symbol/margin/swap settings, and warmup
  "prolog" bar handling is undocumented. Kept experimental.

## Account / symbol-properties risk

The tester takes digits, contract size, margin, swap and lot limits
from the symbol settings of the last connected trade server. The
workflow accepts optional secrets `MT4_DEMO_LOGIN`,
`MT4_DEMO_PASSWORD`, `MT4_DEMO_SERVER` for a demo account; with them,
login happens via the startup config and symbol properties are real.
CI runs #5–#10 proved the offline route does not work: a fresh
generic install has no `config\<Server>.srv`, the terminal never
attempts login and the tester never starts. An MT5 demo account
cannot log into MT4 either.

**Auto-registration route (user consented):** dispatch with
`create_demo_account=true` and repo secrets `DEMO_REG_NAME`,
`DEMO_REG_EMAIL`, `DEMO_REG_PHONE` set. After install/compile/
history placement, `tools/mt4/open_demo_account.ps1` GUI-drives the
Open-an-Account wizard (search MetaQuotes → MetaQuotes-Demo → new
demo account → personal-data form, deposit/leverage/currency left
at defaults → accept terms → register), scrapes the issued
login/password/server in memory and writes them to a temp JSON
outside the repo. The workflow step masks every value
(`::add-mask::`), exports `MT4_DEMO_*` via `GITHUB_ENV` for the
config/tester steps and deletes the file; registration data and
credentials are never logged (stage markers and lengths only, UIA
dump on failure has Edit/Text names redacted). History is already
installed into `history\MetaQuotes-Demo\`. The account is created
fresh per run and discarded with the runner. Wizard selectors are
unverified until the first such run; failure output (failed stage +
redacted UIA tree + srv list) is designed to pin them.

## Files to push (one batch)

- `MQL4/Experts/Hourly_Rea.mq4` — original source, unmodified
- `tools/mt4/ticks_to_mt4.py`
- `tools/mt4/make_tester_config.py`
- `tools/mt4/parse_mt4_report.py`
- `.github/workflows/mt4-backtest.yml` — workflow file: needs the
  PAT route, the GitHub App cannot write workflow files
- `tests/test_mt4_pipeline.py` (optional)

Dispatch defaults already encode the requested run: GBPUSD, sell,
2026-12-09 → 2026-12-25, H1, deposit 10000.

## Local validation done

- `tests/test_mt4_pipeline.py`: synthetic ticks → HST round-trip
  (header/record layout, tick volume, median spread), FXT structure
  (728 + n×56, header fields), converter CLI, config generation
  (keys, MT4 timeframe values, password never printed), report parser
  (UTF-16 sample report, deposit guard). All passed.
- Workflow YAML parses; PowerShell blocks brace/paren-balanced and
  mirror the proven MT5 workflow patterns (no local pwsh available).

## Only a CI smoke run can prove

1. `mt4oldsetup.exe` still downloads, is MetaQuotes-signed, silent
   `/auto /path:` install works, and it is really MT4 (not MT5).
2. First portable run unpacks `MQL4\Experts`; MetaEditor CLI compile
   produces `.ex4` with 0 errors.
3. Offline vs demo-login symbol/history behaviour (see above).
4. Tester actually starts from the startup config, consumes the
   `.set` inputs and deposit, finishes, and writes `mt4-report.htm`
   where the parser expects it.
5. Modelling quality / mismatched-chart errors in the real report.
