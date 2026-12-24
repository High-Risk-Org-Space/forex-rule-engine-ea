//+------------------------------------------------------------------+
//| SleeveEA.mq5 — aggressive side-sleeve trend compounder (v1)      |
//|                                                                  |
//| Role: isolated side sleeve. Main long-term book lives elsewhere  |
//| and shares no margin with this account. Inside the sleeve:       |
//| trend-episode state machine, core runner + scalp tranches,      |
//| fixed-fractional compounding sizing, anti-martingale adds,       |
//| hard episode budget + peak giveback halt, pre-order risk checks. |
//|                                                                  |
//| Strategy is data: condition strings passed as inputs. Defaults   |
//| are a public dummy example. Real condition sets are supplied    |
//| outside the repository and are never printed or logged.          |
//| Live trading is OFF by default; tester is always allowed.        |
//|                                                                  |
//| Grammar (AND only): TF:INDICATOR(params).FIELD@shift OP value    |
//|   H4:MACD(12,26,9).MAIN@1>0   M15:BOLL(20,2).PCTB@1<15           |
//| Indicators: MACD(MAIN|SIGNAL|HIST), BOLL(PCTB|UPPER|LOWER|MID),  |
//|   RSI(VALUE), EMA(CLOSE_MINUS_EMA_PIPS), ATR(VALUE_PIPS)         |
//+------------------------------------------------------------------+
#property strict
#property version "1.000"
#property description "Aggressive side-sleeve trend compounder. Dummy defaults; real conditions supplied outside repo."

#include <Trade\Trade.mqh>

//--- strategy condition sets (dummy public example)
input string InpTrendLong   = "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0;H4:MACD(12,26,9).MAIN@1>0";
input string InpTrendShort  = "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1<0;H4:MACD(12,26,9).MAIN@1<0";
input string InpEntryLong   = "M15:RSI(14).VALUE@1<35;M15:BOLL(20,2).PCTB@1<15";
input string InpEntryShort  = "M15:RSI(14).VALUE@1>65;M15:BOLL(20,2).PCTB@1>85";
input ENUM_TIMEFRAMES InpSignalTimeframe = PERIOD_M15;
// false: evaluate trend/entry conditions once per signal bar (closed-bar
// signals). true: evaluate on every tick — only adds information when
// conditions read the forming bar (@0) or windows flip intrabar; position
// management/supervision already run every tick either way.
input bool   InpEvaluateEveryTick = false;
// Simulated commission (account currency per lot per side). MT5 tester
// commission for custom symbols lives in GUI advanced settings with no
// reliable config-file route, so the EA tracks it: total printed on
// deinit as SIM_COMMISSION_TOTAL for aggregate adjustment. 0 = off.
input double InpCommissionPerLotPerSide = 0.0;
// Trend-rider mode: few leveraged holds through the trend window, wide
// percentage stop/trail, pyramid on favourable moves. No pullback scalp
// churn. Entry is immediate when trend is active.
input bool   InpRiderMode             = false;
input double InpRiderLeverage         = 2.0;   // initial notional / equity
input double InpRiderMaxLeverage      = 4.0;   // after pyramiding
input double InpRiderAddLeverage      = 0.5;   // per pyramid add
input double InpRiderAddStepPercent   = 2.0;   // favourable move per add
input double InpRiderStopPercent      = 3.0;   // initial stop, % of price
input double InpRiderTrailPercent     = 2.5;   // trail distance, % of price
input double InpRiderTrailArmPercent  = 2.0;   // arm trail after this move

//--- strategy benchmark modes (orthogonal; defaults = current behaviour)
// Pyramid shape applied inside one trend episode. Shares are of
// InpPyramidTotalRiskPercent (planned stack risk), not of notional.
// PYR_HYBRID = decreasing 50/30/20 stack, then pullback scalp harvesting
// resumes once the stack is complete.
enum PyramidMode
  {
   PYR_CURRENT = 0,        // repeated pullback entries (current)
   PYR_DECREASING = 1,     // 50/30/20 on +ATR continuation
   PYR_EQUAL_BREAKOUT = 2, // equal thirds on channel breakout
   PYR_ACCELERATING = 3,   // 20/35/45 probe, adds need locked profit
   PYR_HYBRID = 4          // 50/30/20 stack + scalp overlay after
  };
enum ExitMode
  {
   EXIT_CURRENT = 0,       // fixed TP, scalp half-at-1R, core BE+trail
   EXIT_SHARED_ATR = 1,    // no TP/partial; shared ATR trail, BE floor
   EXIT_DONCHIAN = 2,      // no TP; BE ratchet, N-bar channel exit
   EXIT_CORE_RUNNER = 3    // scale-out partials + runner ATR trail
  };
enum SizingMode
  {
   SIZE_FIXED = 0,                 // flat risk % every entry
   SIZE_ANTI_MARTINGALE = 1,       // current mild streak multiplier
   SIZE_ANTI_MARTINGALE_STRONG = 2,// 1x -> 1.5x -> 2x, reset on loss
   SIZE_FRACTIONAL_KELLY = 3,      // capped fractional-Kelly risk %
   SIZE_AGGRESSIVE_LADDER = 4      // 2% base, 3-4% win streak, cut on losses
  };
input PyramidMode InpPyramidMode = PYR_CURRENT;
input ExitMode    InpExitMode    = EXIT_CURRENT;
input SizingMode  InpSizingMode  = SIZE_ANTI_MARTINGALE;
// Planned total risk of a 3-tranche pyramid stack, % of equity before the
// sizing multiplier. Default 2.25 = 3 x the current 0.75%/entry, so a
// completed stack risks about what three current entries risk.
input double InpPyramidTotalRiskPercent = 2.25;
input double InpPyramidAddAtrStep       = 1.0;  // favourable ATRs per add
input int    InpBreakoutBars            = 20;   // swing/channel lookback
input int    InpDonchianExitBars        = 20;   // channel-exit lookback
// Fractional-Kelly assumptions (estimates, not measured edge): risk % =
// InpKellyFraction * (p - (1-p)/payoff), expressed as a multiplier on
// InpRiskPerEntryPercent and capped by InpKellyMaxMultiplier.
input double InpKellyWinRate       = 0.55;
input double InpKellyPayoff        = 1.2;   // avg win / avg loss in R
input double InpKellyFraction      = 0.10;  // tenth-Kelly: estimation error
input double InpKellyMaxMultiplier = 2.0;
// Aggressive ladder target risk % of equity per entry/stack by streak:
// 2% base, 3% after 1 win, 4% after 2+ wins, 1% after 1 loss,
// 0.5% after 2+ losses. Effective risk capped below.
input double InpAggressiveMaxRiskPercent = 4.5;

//--- aggressive sleeve risk profile (sleeve-level, not portfolio-level)
input double InpRiskPerEntryPercent   = 0.75;  // % of sleeve equity per entry
input double InpEpisodeBudgetPercent  = 7.5;   // max loss per trend episode
input double InpGivebackPercent       = 3.0;   // peak-to-trough halt inside episode
input double InpDailyLossHaltPercent  = 4.0;   // stop for the day
input int    InpMaxAttemptsPerEpisode = 30;
input int    InpMaxConcurrentTranches = 6;
input int    InpMaxEntriesPerDay      = 20;
input double InpMaxEffectiveLeverage  = 5.0;   // aggregate notional / equity cap
input double InpMaxMarginUsePercent   = 35.0;  // margin / equity cap
input double InpMinFreeMarginPercent  = 50.0;  // free margin after order, % of equity
input int    InpAtrPeriod             = 14;
input double InpMinAtrPips            = 8.0;   // diagnostics: low-ATR entries bled
input double InpCoreSlAtrMult         = 2.0;
input double InpCoreTpR               = 1.0;   // core target in R
input double InpScalpSlAtrMult        = 1.5;
input double InpScalpTpR              = 1.0;   // scalp target in R
input double InpTrailAtrMult          = 2.0;
input int    InpMaxSpreadPoints       = 30;
input double InpMinTargetCostMultiple = 4.0;   // target >= N x spread distance
input int    InpEntryCooldownMinutes  = 15;
input int    InpSessionStartHour      = 9;     // server time
input int    InpSessionEndHour        = 13;    // server time, exclusive
input long   InpMagic                 = 20261220;
input bool   InpEnableLiveTrading     = false;
input string InpConditionsFile        = "";  // e.g. conditions.txt in MQL5/Files (or Common/Files); overrides condition inputs
// Directional bias windows (professional term for rise/fall dates):
// comma-separated inclusive date ranges, server time, e.g.
// "2000-01-26..2000-02-02,2001-06-30..2001-07-02". When either list is
// non-empty, windows are the authoritative trend regime: long only inside
// bullish windows, short only inside bearish windows, flat outside, and an
// open episode closes when its window ends. Entry conditions still time
// entries. Supplied via conditions file keys BULLISH_WINDOWS/BEARISH_WINDOWS
// (secrets in CI); never logged.
input string InpBullishWindows        = "";
input string InpBearishWindows        = "";
// Manual directional bias: the user states the trend call, the EA does
// all short-term execution (pullback entries, pyramiding, exits, risk).
// +1 long only, -1 short only, 0 = off (windows/conditions decide).
// Overrides windows and trend conditions while active. Bias expires
// InpBiasValidHours after EA start/restart (0 = until changed); on
// expiry the episode closes and no new entries open.
input int    InpManualBias            = 0;
input double InpBiasValidHours        = 0.0;

struct Condition
  {
   ENUM_TIMEFRAMES tf;
   string          indicator;
   double          p1, p2, p3;
   string          field;
   int             shift;
   string          op;
   double          value;
   int             handle;
  };

struct PosMeta
  {
   ulong  ticket;
   bool   isCore;
   double riskDist;    // initial SL distance in price terms (1R)
   bool   partialDone;
   bool   bucketed;
   int    entryHour;
   double atrPips;
   long   spreadPts;
   double mfeR;
   double maeR;
   bool   isPyramid;
   int    pyramidStage;  // 0..2 for pyramid tranches, -1 otherwise
  };

enum EpisodeState { STATE_FLAT = 0, STATE_LONG = 1, STATE_SHORT = -1 };

Condition    g_trendLong[], g_trendShort[], g_entryLong[], g_entryShort[];
datetime     g_bullishStart[], g_bullishEnd[];   // end exclusive (day after)
datetime     g_bearishStart[], g_bearishEnd[];
bool         g_useWindows = false;
double       g_simCommissionTotal = 0.0;
// Aggregate-only diagnostics (counts, never condition values).
long         g_diagEvals = 0, g_diagTrend = 0, g_diagEntry = 0;
long         g_diagTry = 0, g_diagTryOk = 0, g_diagGate = 0;
// Aggregate outcome stats (counts/sums only, no trade list).
long         g_statWins = 0, g_statLosses = 0, g_statEpisodes = 0, g_statEpisodesWon = 0;
double       g_statGrossWin = 0.0, g_statGrossLoss = 0.0, g_statSwap = 0.0;
double       g_statPeakEquity = 0.0, g_statMaxDrawdown = 0.0;
double       g_riderLastAddPrice = 0.0;
// Entry diagnostics buckets: net P&L and counts, aggregates only.
double       g_bHourNet[24];  long g_bHourN[24];
double       g_bAtrNet[3];    long g_bAtrN[3];
double       g_bSpreadNet[3]; long g_bSpreadN[3];
double       g_bMfeSum = 0.0, g_bMaeSum = 0.0; long g_bExcN = 0;
double       g_riderPeakPrice = 0.0;
PosMeta      g_meta[];
CTrade       g_trade;
int          g_atrHandle = INVALID_HANDLE;
datetime     g_lastBarTime = 0;
datetime     g_biasStartTime = 0;
EpisodeState g_state = STATE_FLAT;
double       g_episodeStartEquity = 0.0;
double       g_episodePeakEquity  = 0.0;
int          g_attempts = 0;
datetime     g_cooldownUntil = 0;
datetime     g_lastEntryTime = 0;
int          g_winStreak = 0, g_lossStreak = 0;
int          g_dayKey = 0;
double       g_dayStartEquity = 0.0;
int          g_entriesToday = 0;
bool         g_dayHalted = false;
// Pyramid stack state for the active episode. Stage = next tranche index
// (0 = none opened yet, 3 = stack complete). Anchor = last tranche entry
// price/ATR, from which the next add's confirmation is measured.
int          g_pyramidStage = 0;
double       g_pyramidAnchorPrice = 0.0;
double       g_pyramidAnchorAtr = 0.0;

//+------------------------------------------------------------------+
//| Condition-string parser / evaluator (same grammar as v0)         |
//+------------------------------------------------------------------+
string Trim(string s)
  {
   StringTrimLeft(s);
   StringTrimRight(s);
   return s;
  }

ENUM_TIMEFRAMES ParseTimeframe(const string s)
  {
   if(s == "M1")  return PERIOD_M1;
   if(s == "M5")  return PERIOD_M5;
   if(s == "M15") return PERIOD_M15;
   if(s == "M30") return PERIOD_M30;
   if(s == "H1")  return PERIOD_H1;
   if(s == "H4")  return PERIOD_H4;
   if(s == "D1")  return PERIOD_D1;
   return PERIOD_CURRENT;
  }

bool ParseCondition(const string raw, Condition &c)
  {
   string s = Trim(raw);
   int colon = StringFind(s, ":");
   int open  = StringFind(s, "(");
   int close = StringFind(s, ")");
   if(colon <= 0 || open <= colon || close <= open)
      return false;
   c.tf = ParseTimeframe(Trim(StringSubstr(s, 0, colon)));
   if(c.tf == PERIOD_CURRENT)
      return false;
   c.indicator = Trim(StringSubstr(s, colon + 1, open - colon - 1));
   string params[];
   int nParams = StringSplit(StringSubstr(s, open + 1, close - open - 1), ',', params);
   c.p1 = (nParams > 0 ? StringToDouble(Trim(params[0])) : 0.0);
   c.p2 = (nParams > 1 ? StringToDouble(Trim(params[1])) : 0.0);
   c.p3 = (nParams > 2 ? StringToDouble(Trim(params[2])) : 0.0);
   string rest = Trim(StringSubstr(s, close + 1));
   if(StringSubstr(rest, 0, 1) != ".")
      return false;
   rest = StringSubstr(rest, 1);
   int opPos = -1;
   for(int i = 0; i < StringLen(rest); i++)
     {
      string ch = StringSubstr(rest, i, 1);
      if(ch == "<" || ch == ">") { opPos = i; break; }
     }
   if(opPos <= 0)
      return false;
   string fieldPart = Trim(StringSubstr(rest, 0, opPos));
   c.shift = 1;
   int at = StringFind(fieldPart, "@");
   if(at >= 0)
     {
      c.shift = (int)StringToInteger(Trim(StringSubstr(fieldPart, at + 1)));
      fieldPart = Trim(StringSubstr(fieldPart, 0, at));
     }
   c.field = fieldPart;
   if(c.shift < 0 || c.shift > 100)
      return false;
   string tail = Trim(StringSubstr(rest, opPos));
   if(StringSubstr(tail, 1, 1) == "=")
     {
      c.op = StringSubstr(tail, 0, 2);
      c.value = StringToDouble(Trim(StringSubstr(tail, 2)));
     }
   else
     {
      c.op = StringSubstr(tail, 0, 1);
      c.value = StringToDouble(Trim(StringSubstr(tail, 1)));
     }
   c.handle = INVALID_HANDLE;
   return true;
  }

int CreateHandle(const Condition &c)
  {
   if(c.indicator == "MACD")
      return iMACD(_Symbol, c.tf, (int)c.p1, (int)c.p2, (int)c.p3, PRICE_CLOSE);
   if(c.indicator == "BOLL")
      return iBands(_Symbol, c.tf, (int)c.p1, 0, c.p2, PRICE_CLOSE);
   if(c.indicator == "RSI")
      return iRSI(_Symbol, c.tf, (int)c.p1, PRICE_CLOSE);
   if(c.indicator == "EMA")
      return iMA(_Symbol, c.tf, (int)c.p1, 0, MODE_EMA, PRICE_CLOSE);
   if(c.indicator == "ATR")
      return iATR(_Symbol, c.tf, (int)c.p1);
   return INVALID_HANDLE;
  }

bool ParseGroup(const string text, Condition &group[],
                const ENUM_TIMEFRAMES tfOverride = PERIOD_CURRENT)
  {
   ArrayResize(group, 0);
   if(Trim(text) == "")
      return false;
   string parts[];
   int n = StringSplit(text, ';', parts);
   for(int i = 0; i < n; i++)
     {
      if(Trim(parts[i]) == "")
         continue;
      Condition c;
      if(!ParseCondition(parts[i], c))
         return false;
      if(tfOverride != PERIOD_CURRENT)
         c.tf = tfOverride;
      c.handle = CreateHandle(c);
      if(c.handle == INVALID_HANDLE)
         return false;
      int idx = ArraySize(group);
      ArrayResize(group, idx + 1);
      group[idx] = c;
     }
   return ArraySize(group) > 0;
  }

double PipSize()
  {
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   return (digits == 3 || digits == 5) ? point * 10.0 : point;
  }

bool BufferValue(const int handle, const int buffer, const int shift, double &out)
  {
   double buf[];
   if(CopyBuffer(handle, buffer, shift, 1, buf) != 1)
      return false;
   out = buf[0];
   return true;
  }

bool ConditionValue(const Condition &c, double &out)
  {
   double a = 0.0, b = 0.0;
   if(c.indicator == "MACD")
     {
      if(c.field == "MAIN")   return BufferValue(c.handle, 0, c.shift, out);
      if(c.field == "SIGNAL") return BufferValue(c.handle, 1, c.shift, out);
      if(c.field == "HIST")
        {
         if(!BufferValue(c.handle, 0, c.shift, a)) return false;
         if(!BufferValue(c.handle, 1, c.shift, b)) return false;
         out = a - b;
         return true;
        }
      return false;
     }
   if(c.indicator == "BOLL")
     {
      if(c.field == "MID")   return BufferValue(c.handle, 0, c.shift, out);
      if(c.field == "UPPER") return BufferValue(c.handle, 1, c.shift, out);
      if(c.field == "LOWER") return BufferValue(c.handle, 2, c.shift, out);
      if(c.field == "PCTB")
        {
         if(!BufferValue(c.handle, 1, c.shift, a)) return false;
         if(!BufferValue(c.handle, 2, c.shift, b)) return false;
         double close = iClose(_Symbol, c.tf, c.shift);
         if(close == 0.0 || a == b) return false;
         out = (close - b) / (a - b) * 100.0;
         return true;
        }
      return false;
     }
   if(c.indicator == "RSI" && c.field == "VALUE")
      return BufferValue(c.handle, 0, c.shift, out);
   if(c.indicator == "EMA" && c.field == "CLOSE_MINUS_EMA_PIPS")
     {
      if(!BufferValue(c.handle, 0, c.shift, a)) return false;
      double close = iClose(_Symbol, c.tf, c.shift);
      if(close == 0.0) return false;
      out = (close - a) / PipSize();
      return true;
     }
   if(c.indicator == "ATR" && c.field == "VALUE_PIPS")
     {
      if(!BufferValue(c.handle, 0, c.shift, a)) return false;
      out = a / PipSize();
      return true;
     }
   return false;
  }

bool EvalGroup(Condition &group[])
  {
   for(int i = 0; i < ArraySize(group); i++)
     {
      double v;
      if(!ConditionValue(group[i], v))
         return false;
      string op = group[i].op;
      double t = group[i].value;
      bool ok = (op == "<"  && v <  t) || (op == "<=" && v <= t) ||
                (op == ">"  && v >  t) || (op == ">=" && v >= t);
      if(!ok)
         return false;
     }
   return true;
  }

void ReleaseGroup(Condition &group[])
  {
   for(int i = 0; i < ArraySize(group); i++)
      if(group[i].handle != INVALID_HANDLE)
         IndicatorRelease(group[i].handle);
  }

//+------------------------------------------------------------------+
//| Position / account helpers                                       |
//+------------------------------------------------------------------+
bool IsOwnPosition()
  {
   return PositionGetString(POSITION_SYMBOL) == _Symbol &&
          PositionGetInteger(POSITION_MAGIC) == InpMagic;
  }

int OwnPositionCount()
  {
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
      if(PositionGetTicket(i) != 0 && IsOwnPosition())
         count++;
   return count;
  }

bool HasCorePosition()
  {
   for(int i = 0; i < ArraySize(g_meta); i++)
      if(g_meta[i].isCore && PositionSelectByTicket(g_meta[i].ticket))
         return true;
   return false;
  }

int MetaIndex(const ulong ticket)
  {
   for(int i = 0; i < ArraySize(g_meta); i++)
      if(g_meta[i].ticket == ticket)
         return i;
   return -1;
  }

void AddMeta(const ulong ticket, const bool isCore, const double riskDist,
             const bool isPyramid = false, const int pyramidStage = -1)
  {
   int idx = ArraySize(g_meta);
   ArrayResize(g_meta, idx + 1);
   g_meta[idx].ticket = ticket;
   g_meta[idx].isCore = isCore;
   g_meta[idx].riskDist = riskDist;
   g_meta[idx].partialDone = false;
   g_meta[idx].bucketed = false;
   MqlDateTime dt; TimeToStruct(TimeCurrent(), dt);
   g_meta[idx].entryHour = dt.hour;
   double atr = 0.0;
   BufferValue(g_atrHandle, 0, 1, atr);
   g_meta[idx].atrPips = (PipSize() > 0.0) ? atr / PipSize() : 0.0;
   g_meta[idx].spreadPts = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   g_meta[idx].mfeR = 0.0;
   g_meta[idx].maeR = 0.0;
   g_meta[idx].isPyramid = isPyramid;
   g_meta[idx].pyramidStage = pyramidStage;
  }

void PruneMeta()
  {
   for(int i = ArraySize(g_meta) - 1; i >= 0; i--)
      if(g_meta[i].bucketed && !PositionSelectByTicket(g_meta[i].ticket))
        {
         int last = ArraySize(g_meta) - 1;
         g_meta[i] = g_meta[last];
         ArrayResize(g_meta, last);
        }
  }

// Aggregate open risk in account currency: sum over ALL positions with a
// stop (any symbol, any magic — the sleeve account should only run this EA,
// but account-wide is the safe denominator).
double AggregateOpenRisk()
  {
   double total = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      string sym = PositionGetString(POSITION_SYMBOL);
      double sl = PositionGetDouble(POSITION_SL);
      if(sl == 0.0)
        {
         total += AccountInfoDouble(ACCOUNT_EQUITY); // unstopped = full risk flag
         continue;
        }
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double volume = PositionGetDouble(POSITION_VOLUME);
      double tickSize = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_SIZE);
      double tickValue = SymbolInfoDouble(sym, SYMBOL_TRADE_TICK_VALUE);
      if(tickSize > 0.0)
         total += MathAbs(entry - sl) / tickSize * tickValue * volume;
     }
   return total;
  }

void CloseAllOwn(const string reason)
  {
   ulong tickets[];
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket != 0 && IsOwnPosition())
        {
         int idx = ArraySize(tickets);
         ArrayResize(tickets, idx + 1);
         tickets[idx] = ticket;
        }
     }
   for(int i = 0; i < ArraySize(tickets); i++)
      g_trade.PositionClose(tickets[i]);
   if(ArraySize(tickets) > 0)
      Print("Episode closed: ", reason, " positions=", ArraySize(tickets));
   ArrayResize(g_meta, 0);
  }

void EndEpisode(const string reason)
  {
   if(g_episodeStartEquity > 0.0)
     {
      g_statEpisodes++;
      // Approx: equity at close vs episode start (positions closed below
      // realise near current equity).
      if(AccountInfoDouble(ACCOUNT_EQUITY) > g_episodeStartEquity)
         g_statEpisodesWon++;
     }
   CloseAllOwn(reason);
   g_state = STATE_FLAT;
   g_attempts = 0;
   g_episodeStartEquity = 0.0;
   g_episodePeakEquity = 0.0;
   g_cooldownUntil = TimeCurrent() +
      (InpRiderMode ? 24 * 3600 : InpEntryCooldownMinutes * 60);
   g_riderPeakPrice = 0.0;
   g_riderLastAddPrice = 0.0;
   g_pyramidStage = 0;
   g_pyramidAnchorPrice = 0.0;
   g_pyramidAnchorAtr = 0.0;
  }

double NormalizeLotsDown(double lots)
  {
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   if(step > 0.0)
      lots = MathFloor(lots / step) * step;
   return MathMin(lots, maxLot);
  }

// Sizing multiplier on the base risk % (per entry, or per pyramid stack).
// Streaks count closed deals (partial closes included), as before.
double SizingMultiplier()
  {
   if(InpSizingMode == SIZE_FIXED)
      return 1.0;
   if(InpSizingMode == SIZE_ANTI_MARTINGALE_STRONG)
     {
      // 1x -> 1.5x -> 2x on consecutive winners; any loss resets to base.
      if(g_lossStreak > 0)
         return 1.0;
      if(g_winStreak >= 2)
         return 2.0;
      if(g_winStreak == 1)
         return 1.5;
      return 1.0;
     }
   if(InpSizingMode == SIZE_AGGRESSIVE_LADDER)
     {
      if(InpRiskPerEntryPercent <= 0.0)
         return 0.0;
      double target = 2.0;
      if(g_lossStreak >= 2)      target = 0.5;
      else if(g_lossStreak == 1) target = 1.0;
      else if(g_winStreak >= 2)  target = 4.0;
      else if(g_winStreak == 1)  target = 3.0;
      return target / InpRiskPerEntryPercent;
     }
   if(InpSizingMode == SIZE_FRACTIONAL_KELLY)
     {
      if(InpRiskPerEntryPercent <= 0.0 || InpKellyPayoff <= 0.0)
         return 0.0;
      double p = MathMax(0.0, MathMin(1.0, InpKellyWinRate));
      double kelly = p - (1.0 - p) / InpKellyPayoff;
      double riskPercent = 100.0 * InpKellyFraction * kelly;
      double mult = riskPercent / InpRiskPerEntryPercent;
      return MathMax(0.0, MathMin(mult, InpKellyMaxMultiplier));
     }
   // SIZE_ANTI_MARTINGALE (default): size up modestly after wins, down
   // after losses. This is the pre-benchmark behaviour, unchanged.
   if(g_winStreak > 0)
      return MathMin(1.0 + 0.15 * g_winStreak, 1.6);
   if(g_lossStreak > 0)
      return MathMax(1.0 - 0.2 * g_lossStreak, 0.5);
   return 1.0;
  }

// Share of the planned stack risk for tranche `stage` (0,1,2).
double PyramidShare(const int stage)
  {
   if(stage < 0 || stage > 2)
      return 0.0;
   if(InpPyramidMode == PYR_DECREASING || InpPyramidMode == PYR_HYBRID)
      return (stage == 0) ? 0.50 : (stage == 1) ? 0.30 : 0.20;
   if(InpPyramidMode == PYR_EQUAL_BREAKOUT)
      return 1.0 / 3.0;
   if(InpPyramidMode == PYR_ACCELERATING)
      return (stage == 0) ? 0.20 : (stage == 1) ? 0.35 : 0.45;
   return 0.0;
  }

// Closed-bar close beyond the prior N-bar swing/channel extreme. The
// channel is bars 2..N+1, so the confirming closed bar (shift 1) is not
// part of its own channel.
bool ChannelBreakout(const bool isLong)
  {
   int bars = MathMax(2, InpBreakoutBars);
   double close1 = iClose(_Symbol, InpSignalTimeframe, 1);
   if(close1 <= 0.0)
      return false;
   if(isLong)
     {
      int idx = iHighest(_Symbol, InpSignalTimeframe, MODE_HIGH, bars, 2);
      if(idx < 0)
         return false;
      double level = iHigh(_Symbol, InpSignalTimeframe, idx);
      return level > 0.0 && close1 > level;
     }
   int idx = iLowest(_Symbol, InpSignalTimeframe, MODE_LOW, bars, 2);
   if(idx < 0)
      return false;
   double level = iLow(_Symbol, InpSignalTimeframe, idx);
   return level > 0.0 && close1 < level;
  }

// Donchian channel exit: closed-bar close through the opposite side of
// the prior N-bar channel (bars 2..N+1, as above).
bool DonchianExitTriggered(const bool isLong)
  {
   int bars = MathMax(2, InpDonchianExitBars);
   double close1 = iClose(_Symbol, InpSignalTimeframe, 1);
   if(close1 <= 0.0)
      return false;
   if(isLong)
     {
      int idx = iLowest(_Symbol, InpSignalTimeframe, MODE_LOW, bars, 2);
      if(idx < 0)
         return false;
      double level = iLow(_Symbol, InpSignalTimeframe, idx);
      return level > 0.0 && close1 < level;
     }
   int idx = iHighest(_Symbol, InpSignalTimeframe, MODE_HIGH, bars, 2);
   if(idx < 0)
      return false;
   double level = iHigh(_Symbol, InpSignalTimeframe, idx);
   return level > 0.0 && close1 > level;
  }

// True when every own position's stop is at/beyond its entry (profit
// locked or breakeven). Also returns aggregate floating profit + swap.
// NOTE: leaves the last scanned position selected; callers must not rely
// on the previous selection afterwards.
bool OwnStackProfitLocked(const bool isLong, double &profit)
  {
   profit = 0.0;
   int count = 0;
   bool locked = true;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !IsOwnPosition())
         continue;
      count++;
      profit += PositionGetDouble(POSITION_PROFIT) +
                PositionGetDouble(POSITION_SWAP);
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl = PositionGetDouble(POSITION_SL);
      if(isLong ? (sl < entry) : (sl == 0.0 || sl > entry))
         locked = false;
     }
   return count > 0 && locked;
  }

// Confirmation gate for pyramid adds (tranches 2 and 3). Measured from
// the previous tranche's entry; never bypasses the session/window/
// cooldown/cost/margin checks around it.
bool PyramidAddConfirmed(const bool isLong)
  {
   if(g_pyramidStage < 1 || g_pyramidStage > 2)
      return false;
   if(g_pyramidAnchorPrice <= 0.0 || g_pyramidAnchorAtr <= 0.0)
      return false;
   if(OwnPositionCount() == 0)
      return false;   // stack already stopped out: no orphan adds
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return false;
   double cur = isLong ? tick.bid : tick.ask;
   double favourable = isLong ? cur - g_pyramidAnchorPrice
                              : g_pyramidAnchorPrice - cur;
   double step = MathMax(InpPyramidAddAtrStep, 0.0);
   bool atrOk = (step > 0.0) ? (favourable >= step * g_pyramidAnchorAtr)
                             : (favourable > 0.0);
   if(InpPyramidMode == PYR_DECREASING || InpPyramidMode == PYR_HYBRID)
      return atrOk;
   if(InpPyramidMode == PYR_EQUAL_BREAKOUT)
      return favourable > 0.0 && ChannelBreakout(isLong);
   if(InpPyramidMode == PYR_ACCELERATING)
     {
      if(!atrOk)
         return false;
      double profit = 0.0;
      if(!OwnStackProfitLocked(isLong, profit))
         return false;
      // Larger layers only from house money: stack in profit with
      // every stop ratcheted to breakeven or better.
      return profit > 0.0;
     }
   return false;
  }

//+------------------------------------------------------------------+
//| Entry with full pre-order checks. Any check fails => no order.  |
//+------------------------------------------------------------------+
// riskPercentOverride >= 0 replaces InpRiskPerEntryPercent (pyramid
// tranches pass total-stack-risk x share). The sizing multiplier and all
// pre-order checks apply either way.
bool TryEntry(const bool isLong, const double riskPercentOverride = -1.0,
              const bool isPyramid = false, const int pyramidStage = -1)
  {
   g_diagTry++;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity <= 0.0)
      return false;
   double atr;
   if(!BufferValue(g_atrHandle, 0, 1, atr) || atr <= 0.0)
      return false;
   if(PipSize() > 0.0 && atr / PipSize() < InpMinAtrPips)
      return false;

   bool isCore = !HasCorePosition();
   double slDist = atr * (isCore ? InpCoreSlAtrMult : InpScalpSlAtrMult);
   // Non-current exit modes run without a fixed TP (trail/channel/partial
   // exits instead). The reference target still drives the cost gate, so
   // TP=0 never weakens the spread check.
   double referenceTpDist = slDist * (isCore ? InpCoreTpR : InpScalpTpR);
   double tpDist = (InpExitMode == EXIT_CURRENT) ? referenceTpDist : 0.0;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return false;
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   long spreadPoints = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spreadPoints > InpMaxSpreadPoints)
      return false;
   // Cost gate: target must be a multiple of round-trip spread distance.
   if(referenceTpDist < InpMinTargetCostMultiple * spreadPoints * point)
      return false;
   long stopsLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
   if(slDist < stopsLevel * point ||
      (tpDist > 0.0 && tpDist < stopsLevel * point))
      return false;

   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickValue <= 0.0)
      return false;

   double riskPercent = (riskPercentOverride >= 0.0)
                        ? riskPercentOverride : InpRiskPerEntryPercent;
   double effectiveRiskPercent = riskPercent * SizingMultiplier();
   if(InpSizingMode == SIZE_AGGRESSIVE_LADDER)
      effectiveRiskPercent = MathMin(effectiveRiskPercent,
                                     InpAggressiveMaxRiskPercent);
   double riskMoney = equity * effectiveRiskPercent / 100.0;
   if(riskMoney <= 0.0)
      return false;
   double lossPerLot = slDist / tickSize * tickValue;
   double lots = NormalizeLotsDown(riskMoney / lossPerLot);
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   if(lots < minLot)
     {
      // Only accept min-lot if its risk is not far above intended.
      if(lossPerLot * minLot > riskMoney * 1.5)
         return false;
      lots = minLot;
     }
   double actualRisk = lossPerLot * lots;

   // Aggregate open-risk cap: never exceed the episode budget in open risk.
   double budgetMoney = (g_episodeStartEquity > 0.0 ? g_episodeStartEquity : equity)
                        * InpEpisodeBudgetPercent / 100.0;
   if(AggregateOpenRisk() + actualRisk > budgetMoney)
      return false;

   ENUM_ORDER_TYPE orderType = isLong ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double price = isLong ? tick.ask : tick.bid;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double sl = NormalizeDouble(isLong ? price - slDist : price + slDist, digits);
   double tp = (tpDist > 0.0)
               ? NormalizeDouble(isLong ? price + tpDist : price - tpDist, digits)
               : 0.0;

   // Aggressive ladder: clamp lots to the margin/leverage caps instead
   // of rejecting outright. At 2-4% risk with a tight ATR stop the
   // effective-leverage cap otherwise rejects every entry (0 deals).
   if(InpSizingMode == SIZE_AGGRESSIVE_LADDER)
     {
      double marginPerLot = 0.0;
      if(!OrderCalcMargin(orderType, _Symbol, 1.0, price, marginPerLot) ||
         marginPerLot <= 0.0)
         return false;
      double maxMarginAfter = equity * InpMaxMarginUsePercent / 100.0;
      long lev = AccountInfoInteger(ACCOUNT_LEVERAGE);
      if(lev > 0)
         maxMarginAfter = MathMin(maxMarginAfter,
                                  InpMaxEffectiveLeverage * equity / lev);
      double freeCap = AccountInfoDouble(ACCOUNT_MARGIN_FREE) -
                       equity * InpMinFreeMarginPercent / 100.0;
      double room = MathMin(maxMarginAfter -
                            AccountInfoDouble(ACCOUNT_MARGIN), freeCap);
      if(room <= 0.0)
         return false;
      double capLots = NormalizeLotsDown(room / marginPerLot);
      if(capLots < lots)
         lots = capLots;
      if(lots < minLot)
         return false;
      actualRisk = lossPerLot * lots;
     }

   double newMargin = 0.0;
   if(!OrderCalcMargin(orderType, _Symbol, lots, price, newMargin))
      return false;
   double marginAfter = AccountInfoDouble(ACCOUNT_MARGIN) + newMargin;
   if(marginAfter / equity * 100.0 > InpMaxMarginUsePercent)
      return false;
   double freeAfter = AccountInfoDouble(ACCOUNT_MARGIN_FREE) - newMargin;
   if(freeAfter < equity * InpMinFreeMarginPercent / 100.0)
      return false;
   long accountLeverage = AccountInfoInteger(ACCOUNT_LEVERAGE);
   if(accountLeverage > 0)
     {
      // Approximate aggregate notional from margin x leverage.
      double effLeverage = marginAfter * accountLeverage / equity;
      if(effLeverage > InpMaxEffectiveLeverage)
         return false;
     }

   MqlTradeRequest req = {};
   MqlTradeCheckResult chk = {};
   req.action = TRADE_ACTION_DEAL;
   req.symbol = _Symbol;
   req.volume = lots;
   req.type = orderType;
   req.price = price;
   req.sl = sl;
   req.tp = tp;
   req.deviation = 10;
   req.magic = InpMagic;
   req.comment = isPyramid ? StringFormat("sleeve-pyr%d", pyramidStage)
                           : (isCore ? "sleeve-core" : "sleeve-scalp");
   if(!OrderCheck(req, chk) || chk.retcode != 0)
      return false;

   bool sent = isLong ? g_trade.Buy(lots, _Symbol, price, sl, tp, req.comment)
                      : g_trade.Sell(lots, _Symbol, price, sl, tp, req.comment);
   if(!sent || g_trade.ResultRetcode() != TRADE_RETCODE_DONE)
     {
      Print("Order failed, retcode=", g_trade.ResultRetcode());
      return false;
     }

   // Register the newest own position as this tranche.
   ulong newest = 0;
   datetime newestTime = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !IsOwnPosition() || MetaIndex(ticket) >= 0)
         continue;
      datetime openTime = (datetime)PositionGetInteger(POSITION_TIME);
      if(openTime >= newestTime)
        {
         newestTime = openTime;
         newest = ticket;
        }
     }
   if(newest != 0)
      AddMeta(newest, isCore, slDist, isPyramid, pyramidStage);
   if(isPyramid)
     {
      g_pyramidAnchorPrice = price;
      g_pyramidAnchorAtr = atr;
      g_pyramidStage = pyramidStage + 1;
     }
   g_diagTryOk++;
   g_attempts++;
   g_entriesToday++;
   g_lastEntryTime = TimeCurrent();
   return true;
  }

//+------------------------------------------------------------------+
//| Trend-rider entry: size by target effective leverage             |
//+------------------------------------------------------------------+
bool TryRiderEntry(const bool isLong, const double leverageChunk)
  {
   g_diagTry++;
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   MqlTick tick;
   if(equity <= 0.0 || !SymbolInfoTick(_Symbol, tick))
      return false;
   double price = isLong ? tick.ask : tick.bid;
   double contract = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
   if(price <= 0.0 || contract <= 0.0)
      return false;
   // Notional per lot in account currency approx: contract * price for
   // USD-quoted; for other quotes this is approximate and margin checks
   // below remain authoritative.
   double lots = NormalizeLotsDown(equity * leverageChunk / (contract * price));
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   if(lots < minLot)
      lots = minLot;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double slDist = price * InpRiderStopPercent / 100.0;
   double sl = NormalizeDouble(isLong ? price - slDist : price + slDist, digits);
   ENUM_ORDER_TYPE orderType = isLong ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   // Aggressive ladder: clamp lots to the margin/leverage caps instead
   // of rejecting outright. At 2-4% risk with a tight ATR stop the
   // effective-leverage cap otherwise rejects every entry (0 deals).
   if(InpSizingMode == SIZE_AGGRESSIVE_LADDER)
     {
      double marginPerLot = 0.0;
      if(!OrderCalcMargin(orderType, _Symbol, 1.0, price, marginPerLot) ||
         marginPerLot <= 0.0)
         return false;
      double maxMarginAfter = equity * InpMaxMarginUsePercent / 100.0;
      long lev = AccountInfoInteger(ACCOUNT_LEVERAGE);
      if(lev > 0)
         maxMarginAfter = MathMin(maxMarginAfter,
                                  InpMaxEffectiveLeverage * equity / lev);
      double freeCap = AccountInfoDouble(ACCOUNT_MARGIN_FREE) -
                       equity * InpMinFreeMarginPercent / 100.0;
      double room = MathMin(maxMarginAfter -
                            AccountInfoDouble(ACCOUNT_MARGIN), freeCap);
      if(room <= 0.0)
         return false;
      double capLots = NormalizeLotsDown(room / marginPerLot);
      if(capLots < lots)
         lots = capLots;
      if(lots < minLot)
         return false;
     }

   double newMargin = 0.0;
   if(!OrderCalcMargin(orderType, _Symbol, lots, price, newMargin))
      return false;
   if((AccountInfoDouble(ACCOUNT_MARGIN) + newMargin) / equity * 100.0 >
      InpMaxMarginUsePercent)
      return false;
   bool sent = isLong ? g_trade.Buy(lots, _Symbol, price, sl, 0.0, "rider")
                      : g_trade.Sell(lots, _Symbol, price, sl, 0.0, "rider");
   if(!sent || g_trade.ResultRetcode() != TRADE_RETCODE_DONE)
     {
      Print("Rider order failed, retcode=", g_trade.ResultRetcode());
      return false;
     }
   g_diagTryOk++;
   g_attempts++;
   g_entriesToday++;
   g_lastEntryTime = TimeCurrent();
   g_riderLastAddPrice = price;
   if(g_riderPeakPrice == 0.0)
      g_riderPeakPrice = price;
   return true;
  }

// Aggregate notional / equity across own positions (approx).
double OwnEffectiveLeverage()
  {
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity <= 0.0)
      return 0.0;
   double contract = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_CONTRACT_SIZE);
   double notional = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !IsOwnPosition())
         continue;
      notional += PositionGetDouble(POSITION_VOLUME) * contract *
                  PositionGetDouble(POSITION_PRICE_CURRENT);
     }
   return notional / equity;
  }

//+------------------------------------------------------------------+
//| Position management: partial TP, breakeven, core trailing        |
//+------------------------------------------------------------------+
void ManagePositions()
  {
   if(InpRiderMode)
     {
      MqlTick rtick;
      if(!SymbolInfoTick(_Symbol, rtick) || OwnPositionCount() == 0)
         return;
      bool isLong = (g_state == STATE_LONG);
      double cur = isLong ? rtick.bid : rtick.ask;
      if(g_riderPeakPrice == 0.0)
         g_riderPeakPrice = cur;
      if(isLong && cur > g_riderPeakPrice) g_riderPeakPrice = cur;
      if(!isLong && cur < g_riderPeakPrice) g_riderPeakPrice = cur;
      // Arm trail after favourable move from first entry price.
      double armDist = g_riderLastAddPrice * InpRiderTrailArmPercent / 100.0;
      bool armed = isLong ? (g_riderPeakPrice - g_riderLastAddPrice >= armDist)
                          : (g_riderLastAddPrice - g_riderPeakPrice >= armDist);
      if(!armed)
         return;
      int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
      double trail = g_riderPeakPrice * InpRiderTrailPercent / 100.0;
      double candidate = NormalizeDouble(
         isLong ? g_riderPeakPrice - trail : g_riderPeakPrice + trail, digits);
      for(int i = PositionsTotal() - 1; i >= 0; i--)
        {
         ulong ticket = PositionGetTicket(i);
         if(ticket == 0 || !IsOwnPosition())
            continue;
         double sl = PositionGetDouble(POSITION_SL);
         if((isLong && candidate > sl) ||
            (!isLong && (sl == 0.0 || candidate < sl)))
            g_trade.PositionModify(ticket, candidate, 0.0);
        }
      return;
     }
   double atr;
   if(!BufferValue(g_atrHandle, 0, 1, atr) || atr <= 0.0)
      return;
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);

   // Donchian exit closes the whole stack on a channel break. The
   // episode itself still ends on trend/window invalidation or a risk
   // halt; a flat pyramid stack re-enters on the next entry signal.
   if(InpExitMode == EXIT_DONCHIAN && g_state != STATE_FLAT &&
      OwnPositionCount() > 0 &&
      DonchianExitTriggered(g_state == STATE_LONG))
     {
      CloseAllOwn("donchian channel exit");
      return;
     }

   PruneMeta();
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || !IsOwnPosition())
         continue;
      int mi = MetaIndex(ticket);
      if(mi < 0)
        {
         // Unknown tranche (restart): adopt with SL distance as 1R.
         double entry0 = PositionGetDouble(POSITION_PRICE_OPEN);
         double sl0 = PositionGetDouble(POSITION_SL);
         AddMeta(ticket, false, MathAbs(entry0 - sl0));
         mi = MetaIndex(ticket);
         if(mi < 0)
            continue;
        }
      bool isLong = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY;
      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl = PositionGetDouble(POSITION_SL);
      double tp = PositionGetDouble(POSITION_TP);
      double volume = PositionGetDouble(POSITION_VOLUME);
      double profitDist = isLong ? tick.bid - entry : entry - tick.ask;
      double riskDist = g_meta[mi].riskDist;
      if(riskDist <= 0.0)
         continue;
      double rNow = profitDist / riskDist;
      if(rNow > g_meta[mi].mfeR) g_meta[mi].mfeR = rNow;
      if(rNow < g_meta[mi].maeR) g_meta[mi].maeR = rNow;

      if(InpExitMode != EXIT_CURRENT)
        {
         double be = NormalizeDouble(isLong ? entry + 2 * point
                                            : entry - 2 * point, digits);
         double curPrice = isLong ? tick.bid : tick.ask;
         long freeze = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
         long stopsLevel = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL);
         double minStopDist = MathMax((double)freeze, (double)stopsLevel) * point;
         if(InpExitMode == EXIT_SHARED_ATR)
           {
            // Shared staged trail: ATR trail for every tranche, with a
            // breakeven floor once price is 1 ATR in profit. No partials.
            if(profitDist > 0.0)
              {
               double trail = atr * InpTrailAtrMult;
               double candidate = isLong ? tick.bid - trail : tick.ask + trail;
               if(profitDist >= atr)
                  candidate = isLong ? MathMax(candidate, be)
                                     : MathMin(candidate, be);
               candidate = NormalizeDouble(candidate, digits);
               if(MathAbs(curPrice - candidate) > minStopDist &&
                  ((isLong && candidate > sl) ||
                   (!isLong && (sl == 0.0 || candidate < sl))))
                  g_trade.PositionModify(ticket, candidate, tp);
              }
            continue;
           }
         if(InpExitMode == EXIT_DONCHIAN)
           {
            // Channel break (above) is the exit; ratchet to breakeven
            // at 1R so later pyramid adds can require locked stops.
            if(profitDist >= riskDist &&
               MathAbs(curPrice - be) > minStopDist &&
               ((isLong && be > sl) || (!isLong && (sl == 0.0 || be < sl))))
               g_trade.PositionModify(ticket, be, tp);
            continue;
           }
         // EXIT_CORE_RUNNER: scale out half (non-core at 1R, core at
         // 2R), then run the remainder on a breakeven-floored ATR trail.
         double partialAt = g_meta[mi].isCore ? 2.0 * riskDist : riskDist;
         if(!g_meta[mi].partialDone && profitDist >= partialAt)
           {
            double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
            double closeVol = NormalizeLotsDown(volume * 0.5);
            if(closeVol >= minLot && volume - closeVol >= minLot)
               g_trade.PositionClosePartial(ticket, closeVol);
            g_meta[mi].partialDone = true;
           }
         if(profitDist >= riskDist)
           {
            double trail = atr * InpTrailAtrMult;
            double candidate = isLong ? MathMax(be, tick.bid - trail)
                                      : MathMin(be, tick.ask + trail);
            candidate = NormalizeDouble(candidate, digits);
            if(MathAbs(curPrice - candidate) > minStopDist &&
               ((isLong && candidate > sl) ||
                (!isLong && (sl == 0.0 || candidate < sl))))
               g_trade.PositionModify(ticket, candidate, tp);
           }
         continue;
        }

      // Scalp: bank half at 1R, move stop to breakeven.
      if(!g_meta[mi].isCore && !g_meta[mi].partialDone && profitDist >= riskDist)
        {
         double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
         double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
         double closeVol = NormalizeLotsDown(volume * 0.5);
         if(closeVol >= minLot && volume - closeVol >= minLot)
            g_trade.PositionClosePartial(ticket, closeVol);
         g_meta[mi].partialDone = true;
         double be = NormalizeDouble(isLong ? entry + 2 * point : entry - 2 * point, digits);
         if((isLong && be > sl) || (!isLong && (sl == 0.0 || be < sl)))
            g_trade.PositionModify(ticket, be, tp);
         continue;
        }

      // Core: breakeven at 1R, then ATR trail.
      if(g_meta[mi].isCore && profitDist >= riskDist)
        {
         double trail = atr * InpTrailAtrMult;
         double candidate = isLong ? MathMax(entry + 2 * point, tick.bid - trail)
                                   : MathMin(entry - 2 * point, tick.ask + trail);
         candidate = NormalizeDouble(candidate, digits);
         long freeze = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL);
         double curPrice = isLong ? tick.bid : tick.ask;
         if(MathAbs(curPrice - candidate) > freeze * point &&
            ((isLong && candidate > sl) || (!isLong && (sl == 0.0 || candidate < sl))))
            g_trade.PositionModify(ticket, candidate, tp);
        }
     }
  }

//+------------------------------------------------------------------+
//| Episode / day risk supervision (every tick)                      |
//+------------------------------------------------------------------+
void Supervise()
  {
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > g_statPeakEquity) g_statPeakEquity = equity;
   if(g_statPeakEquity - equity > g_statMaxDrawdown)
      g_statMaxDrawdown = g_statPeakEquity - equity;
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   int dayKey = dt.year * 1000 + dt.day_of_year;
   if(dayKey != g_dayKey)
     {
      g_dayKey = dayKey;
      g_dayStartEquity = equity;
      g_entriesToday = 0;
      g_dayHalted = false;
     }
   if(!g_dayHalted && g_dayStartEquity > 0.0 &&
      equity <= g_dayStartEquity * (1.0 - InpDailyLossHaltPercent / 100.0))
     {
      g_dayHalted = true;
      if(g_state != STATE_FLAT)
         EndEpisode("daily loss halt");
      Print("Daily loss halt triggered.");
      return;
     }
   if(g_state == STATE_FLAT || g_episodeStartEquity <= 0.0)
      return;
   if(equity > g_episodePeakEquity)
      g_episodePeakEquity = equity;
   if(equity <= g_episodeStartEquity * (1.0 - InpEpisodeBudgetPercent / 100.0))
      EndEpisode("episode budget exhausted");
   else if(g_episodePeakEquity > g_episodeStartEquity &&
           g_episodePeakEquity - equity >= g_episodeStartEquity * InpGivebackPercent / 100.0)
      EndEpisode("peak giveback halt");
  }

bool InSession()
  {
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   if(InpSessionStartHour <= InpSessionEndHour)
      return dt.hour >= InpSessionStartHour && dt.hour < InpSessionEndHour;
   return dt.hour >= InpSessionStartHour || dt.hour < InpSessionEndHour;
  }

// Parse "YYYY-MM-DD..YYYY-MM-DD,..." (single date = one day).
bool ParseWindows(const string spec, datetime &starts[], datetime &ends[])
  {
   ArrayResize(starts, 0);
   ArrayResize(ends, 0);
   if(StringLen(spec) == 0)
      return true;
   string ranges[];
   int n = StringSplit(spec, ',', ranges);
   for(int i = 0; i < n; i++)
     {
      string r = ranges[i];
      StringTrimLeft(r);
      StringTrimRight(r);
      if(StringLen(r) == 0)
         continue;
      string from = r, to = r;
      int dots = StringFind(r, "..");
      if(dots >= 0)
        {
         from = StringSubstr(r, 0, dots);
         to = StringSubstr(r, dots + 2);
        }
      StringTrimLeft(from); StringTrimRight(from);
      StringTrimLeft(to);   StringTrimRight(to);
      datetime start = StringToTime(from);
      datetime endDay = StringToTime(to);
      if(start <= 0 || endDay < start)
         return false;
      int k = ArraySize(starts);
      ArrayResize(starts, k + 1);
      ArrayResize(ends, k + 1);
      starts[k] = start;
      ends[k] = endDay + 86400;   // inclusive end date
     }
   return true;
  }

bool InWindows(const datetime now, const datetime &starts[], const datetime &ends[])
  {
   for(int i = 0; i < ArraySize(starts); i++)
      if(now >= starts[i] && now < ends[i])
         return true;
   return false;
  }

// Load condition overrides from file (secret-injected in CI, local file
// live). Format: TREND_LONG=... etc. Values are never printed.
bool LoadConditionsFile(string &trendLong, string &trendShort,
                        string &entryLong, string &entryShort,
                        string &bullishWindows, string &bearishWindows)
  {
   int h = FileOpen(InpConditionsFile, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
      h = FileOpen(InpConditionsFile, FILE_READ | FILE_TXT | FILE_ANSI | FILE_COMMON);
   if(h == INVALID_HANDLE)
     {
      Print("Conditions file not found; refusing to start.");
      return false;
     }
   while(!FileIsEnding(h))
     {
      string line = FileReadString(h);
      StringTrimLeft(line);
      StringTrimRight(line);
      int eq = StringFind(line, "=");
      if(eq <= 0)
         continue;
      string key = StringSubstr(line, 0, eq);
      string value = StringSubstr(line, eq + 1);
      if(key == "TREND_LONG")       trendLong = value;
      else if(key == "TREND_SHORT") trendShort = value;
      else if(key == "ENTRY_LONG")  entryLong = value;
      else if(key == "ENTRY_SHORT") entryShort = value;
      else if(key == "BULLISH_WINDOWS") bullishWindows = value;
      else if(key == "BEARISH_WINDOWS") bearishWindows = value;
     }
   FileClose(h);
   bool haveWindows = StringLen(bullishWindows) > 0 ||
                      StringLen(bearishWindows) > 0;
   return StringLen(entryLong) > 0 && StringLen(entryShort) > 0 &&
          (haveWindows ||
           (StringLen(trendLong) > 0 && StringLen(trendShort) > 0));
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   g_biasStartTime = TimeCurrent();
   string trendLong = InpTrendLong, trendShort = InpTrendShort;
   string entryLong = InpEntryLong, entryShort = InpEntryShort;
   string bullishWindows = InpBullishWindows;
   string bearishWindows = InpBearishWindows;
   if(StringLen(InpConditionsFile) > 0 &&
      !LoadConditionsFile(trendLong, trendShort, entryLong, entryShort,
                          bullishWindows, bearishWindows))
      return INIT_PARAMETERS_INCORRECT;
   if(!ParseWindows(bullishWindows, g_bullishStart, g_bullishEnd) ||
      !ParseWindows(bearishWindows, g_bearishStart, g_bearishEnd))
     {
      Print("Invalid bias windows; refusing to start.");
      return INIT_PARAMETERS_INCORRECT;
     }
   g_useWindows = ArraySize(g_bullishStart) > 0 ||
                  ArraySize(g_bearishStart) > 0;
   if((!g_useWindows &&
       (!ParseGroup(trendLong, g_trendLong) ||
        !ParseGroup(trendShort, g_trendShort))) ||
      !ParseGroup(entryLong, g_entryLong, InpSignalTimeframe) ||
      !ParseGroup(entryShort, g_entryShort, InpSignalTimeframe))
     {
      Print("Invalid condition set; refusing to start.");
      return INIT_PARAMETERS_INCORRECT;
     }
   g_atrHandle = iATR(_Symbol, InpSignalTimeframe, InpAtrPeriod);
   if(g_atrHandle == INVALID_HANDLE)
      return INIT_FAILED;
   if(InpPyramidMode != PYR_CURRENT && InpPyramidTotalRiskPercent <= 0.0)
     {
      Print("Pyramid total risk must be positive; refusing to start.");
      return INIT_PARAMETERS_INCORRECT;
     }
   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetDeviationInPoints(10);
   PrintFormat("SleeveEA v1 initialised. pyramid=%d exit=%d sizing=%d rider=%s. Conditions are not logged.",
               (int)InpPyramidMode, (int)InpExitMode, (int)InpSizingMode,
               InpRiderMode ? "true" : "false");
   if(InpRiderMode && (InpPyramidMode != PYR_CURRENT ||
                       InpExitMode != EXIT_CURRENT ||
                       InpSizingMode != SIZE_ANTI_MARTINGALE))
      Print("WARNING: rider mode ignores pyramid/exit/sizing benchmark modes.");
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   if(InpCommissionPerLotPerSide > 0.0)
      PrintFormat("SIM_COMMISSION_TOTAL=%.2f", g_simCommissionTotal);
   PrintFormat("DIAG evals=%I64d trend=%I64d entry=%I64d try=%I64d ok=%I64d gate=%I64d",
               g_diagEvals, g_diagTrend, g_diagEntry, g_diagTry, g_diagTryOk, g_diagGate);
   double pf = (g_statGrossLoss < 0.0) ? g_statGrossWin / -g_statGrossLoss : 0.0;
   PrintFormat("STATS wins=%I64d losses=%I64d grossWin=%.2f grossLoss=%.2f pf=%.2f swap=%.2f maxDD=%.2f episodes=%I64d episodesWon=%I64d",
               g_statWins, g_statLosses, g_statGrossWin, g_statGrossLoss, pf,
               g_statSwap, g_statMaxDrawdown, g_statEpisodes, g_statEpisodesWon);
   for(int h = 0; h < 24; h++)
      if(g_bHourN[h] > 0)
         PrintFormat("BUCKET hour=%d n=%I64d net=%.2f", h, g_bHourN[h], g_bHourNet[h]);
   PrintFormat("BUCKET atr low(<8p) n=%I64d net=%.2f mid(8-15p) n=%I64d net=%.2f high(>15p) n=%I64d net=%.2f",
               g_bAtrN[0], g_bAtrNet[0], g_bAtrN[1], g_bAtrNet[1], g_bAtrN[2], g_bAtrNet[2]);
   PrintFormat("BUCKET spread tight(<=10) n=%I64d net=%.2f mid(11-20) n=%I64d net=%.2f wide(>20) n=%I64d net=%.2f",
               g_bSpreadN[0], g_bSpreadNet[0], g_bSpreadN[1], g_bSpreadNet[1],
               g_bSpreadN[2], g_bSpreadNet[2]);
   if(g_bExcN > 0)
      PrintFormat("BUCKET excursion n=%I64d avgMFE=%.2fR avgMAE=%.2fR",
                  g_bExcN, g_bMfeSum / g_bExcN, g_bMaeSum / g_bExcN);
   ReleaseGroup(g_trendLong);
   ReleaseGroup(g_trendShort);
   ReleaseGroup(g_entryLong);
   ReleaseGroup(g_entryShort);
   if(g_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_atrHandle);
  }

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;
   if(!HistoryDealSelect(trans.deal))
      return;
   if(HistoryDealGetInteger(trans.deal, DEAL_MAGIC) != InpMagic)
      return;
   if(InpCommissionPerLotPerSide > 0.0)
      g_simCommissionTotal += HistoryDealGetDouble(trans.deal, DEAL_VOLUME) *
                              InpCommissionPerLotPerSide;
   long entry = HistoryDealGetInteger(trans.deal, DEAL_ENTRY);
   if(entry != DEAL_ENTRY_OUT && entry != DEAL_ENTRY_INOUT)
      return;
   double net = HistoryDealGetDouble(trans.deal, DEAL_PROFIT) +
                HistoryDealGetDouble(trans.deal, DEAL_SWAP) +
                HistoryDealGetDouble(trans.deal, DEAL_COMMISSION);
   g_statSwap += HistoryDealGetDouble(trans.deal, DEAL_SWAP);
   if(net > 0.0)      { g_statWins++;   g_statGrossWin += net; }
   else if(net < 0.0) { g_statLosses++; g_statGrossLoss += net; }
   ulong posId = (ulong)HistoryDealGetInteger(trans.deal, DEAL_POSITION_ID);
   int mi = MetaIndex(posId);
   if(mi >= 0)
     {
      int h = g_meta[mi].entryHour;
      if(h >= 0 && h < 24) { g_bHourNet[h] += net; g_bHourN[h]++; }
      int ab = (g_meta[mi].atrPips < 8.0) ? 0 : (g_meta[mi].atrPips <= 15.0) ? 1 : 2;
      g_bAtrNet[ab] += net; g_bAtrN[ab]++;
      int sb = (g_meta[mi].spreadPts <= 10) ? 0 : (g_meta[mi].spreadPts <= 20) ? 1 : 2;
      g_bSpreadNet[sb] += net; g_bSpreadN[sb]++;
      if(!PositionSelectByTicket(posId))
        {
         g_bMfeSum += g_meta[mi].mfeR;
         g_bMaeSum += g_meta[mi].maeR;
         g_bExcN++;
         g_meta[mi].bucketed = true;
        }
     }
   if(net > 0.0)      { g_winStreak++;  g_lossStreak = 0; }
   else if(net < 0.0) { g_lossStreak++; g_winStreak = 0; }
  }

void OnTick()
  {
   bool inTester = (bool)MQLInfoInteger(MQL_TESTER);
   if(!inTester && !InpEnableLiveTrading)
      return;

   Supervise();
   ManagePositions();

   if(!InpEvaluateEveryTick)
     {
      datetime barTime = iTime(_Symbol, InpSignalTimeframe, 0);
      if(barTime == 0 || barTime == g_lastBarTime)
         return;
      g_lastBarTime = barTime;
     }

   bool trendLong, trendShort;
   if(g_useWindows)
     {
      datetime now = TimeCurrent();
      trendLong = InWindows(now, g_bullishStart, g_bullishEnd);
      trendShort = InWindows(now, g_bearishStart, g_bearishEnd);
      if(trendLong && trendShort)   // overlapping windows: stand aside
        {
         trendLong = false;
         trendShort = false;
        }
     }
   else
     {
      trendLong = EvalGroup(g_trendLong);
      trendShort = EvalGroup(g_trendShort);
     }

   // Manual bias overrides every other trend source while active.
   if(InpManualBias != 0)
     {
      bool biasLive = (InpBiasValidHours <= 0.0 ||
                       TimeCurrent() - g_biasStartTime <
                          (datetime)(InpBiasValidHours * 3600.0));
      trendLong  = biasLive && InpManualBias > 0;
      trendShort = biasLive && InpManualBias < 0;
     }

   // Trend invalidation ends the episode, whatever is open.
   if(g_state == STATE_LONG && !trendLong)
     {
      EndEpisode("long trend invalidated");
      return;
     }
   if(g_state == STATE_SHORT && !trendShort)
     {
      EndEpisode("short trend invalidated");
      return;
     }

   g_diagEvals++;
   if(trendLong || trendShort) g_diagTrend++;
   if(InpRiderMode)
     {
      if(g_dayHalted)
         return;
      bool wantLong = trendLong && !trendShort;
      bool wantShort = trendShort && !trendLong;
      if(!wantLong && !wantShort)
         return;
      if(g_state == STATE_FLAT)
        {
         if(TimeCurrent() < g_cooldownUntil)
            return;
         g_state = wantLong ? STATE_LONG : STATE_SHORT;
         g_episodeStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
         g_episodePeakEquity = g_episodeStartEquity;
         g_attempts = 0;
         g_riderPeakPrice = 0.0;
         g_diagEntry++;
         if(!TryRiderEntry(wantLong, InpRiderLeverage))
            g_state = STATE_FLAT;
         return;
        }
      // Pyramid on favourable steps while trend holds.
      MqlTick tick;
      if(!SymbolInfoTick(_Symbol, tick))
         return;
      double cur = wantLong ? tick.ask : tick.bid;
      double step = g_riderLastAddPrice * InpRiderAddStepPercent / 100.0;
      bool stepped = wantLong ? (cur - g_riderLastAddPrice >= step)
                              : (g_riderLastAddPrice - cur >= step);
      if(stepped && OwnEffectiveLeverage() + InpRiderAddLeverage <=
                     InpRiderMaxLeverage + 0.01)
        {
         g_diagEntry++;
         TryRiderEntry(wantLong, InpRiderAddLeverage);
        }
      return;
     }
   if(g_dayHalted || !InSession())
     { g_diagGate++; return; }
   if(TimeCurrent() < g_cooldownUntil)
      return;
   if(TimeCurrent() - g_lastEntryTime < InpEntryCooldownMinutes * 60)
      return;
   if(g_entriesToday >= InpMaxEntriesPerDay)
      return;
   if(OwnPositionCount() >= InpMaxConcurrentTranches)
      return;

   if(g_state == STATE_FLAT)
     {
      // Start an episode only when trend AND entry timing agree.
      if(trendLong && EvalGroup(g_entryLong))
        {
         g_diagEntry++;
         g_state = STATE_LONG;
         g_episodeStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
         g_episodePeakEquity = g_episodeStartEquity;
         g_attempts = 0;
         g_pyramidStage = 0;
         g_pyramidAnchorPrice = 0.0;
         g_pyramidAnchorAtr = 0.0;
         bool okLong = (InpPyramidMode == PYR_CURRENT)
                       ? TryEntry(true)
                       : TryEntry(true,
                                  InpPyramidTotalRiskPercent * PyramidShare(0),
                                  true, 0);
         if(!okLong)
            g_state = STATE_FLAT;
        }
      else if(trendShort && EvalGroup(g_entryShort))
        {
         g_diagEntry++;
         g_state = STATE_SHORT;
         g_episodeStartEquity = AccountInfoDouble(ACCOUNT_EQUITY);
         g_episodePeakEquity = g_episodeStartEquity;
         g_attempts = 0;
         g_pyramidStage = 0;
         g_pyramidAnchorPrice = 0.0;
         g_pyramidAnchorAtr = 0.0;
         bool okShort = (InpPyramidMode == PYR_CURRENT)
                        ? TryEntry(false)
                        : TryEntry(false,
                                   InpPyramidTotalRiskPercent * PyramidShare(0),
                                   true, 0);
         if(!okShort)
            g_state = STATE_FLAT;
        }
      return;
     }

   // Inside an episode: keep harvesting pullbacks while trend holds.
   if(g_attempts >= InpMaxAttemptsPerEpisode)
      return;
   bool episodeLong = (g_state == STATE_LONG);
   if(episodeLong ? !trendLong : !trendShort)
      return;
   if(InpPyramidMode != PYR_CURRENT)
     {
      if(OwnPositionCount() == 0)
        {
         // Stack stopped out (or completed and exited) while the trend
         // episode is still valid: start a fresh stack on the next entry
         // signal instead of staying dead for the rest of the episode.
         // Attempts/cooldown/session gates above still bound re-entry.
         g_pyramidStage = 0;
         g_pyramidAnchorPrice = 0.0;
         g_pyramidAnchorAtr = 0.0;
         if(episodeLong ? EvalGroup(g_entryLong) : EvalGroup(g_entryShort))
            TryEntry(episodeLong,
                     InpPyramidTotalRiskPercent * PyramidShare(0),
                     true, 0);
         return;
        }
      if(g_pyramidStage < 3)
        {
         // Stack incomplete: adds only on confirmation, no pullback
         // entries diluting the shape being benchmarked.
         if(g_pyramidStage >= 1 && PyramidAddConfirmed(episodeLong))
            TryEntry(episodeLong,
                     InpPyramidTotalRiskPercent *
                     PyramidShare(g_pyramidStage),
                     true, g_pyramidStage);
         return;
        }
      if(InpPyramidMode != PYR_HYBRID)
         return;   // one live stack at a time in the pure pyramid modes
      // Hybrid: stack complete, fall through to scalp harvesting.
     }
   if(episodeLong && EvalGroup(g_entryLong))
      TryEntry(true);
   else if(!episodeLong && EvalGroup(g_entryShort))
      TryEntry(false);
  }
//+------------------------------------------------------------------+
