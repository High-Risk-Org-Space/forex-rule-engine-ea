//+------------------------------------------------------------------+
//| RuleEngineEA.mq5                                                 |
//| Generic multi-timeframe condition-string engine (prototype).    |
//|                                                                  |
//| The strategy is data: condition strings passed as inputs.        |
//| Default inputs are a public dummy example, not a tuned system.   |
//| Real condition sets are supplied outside the repository          |
//| (local input/file, or CI secret at test time) and never printed. |
//|                                                                  |
//| Grammar (AND only in v0):                                        |
//|   TF:INDICATOR(params).FIELD@shift OP value ; ...                |
//|   H4:MACD(12,26,9).MAIN@1>0                                      |
//|   M15:BOLL(20,2).PCTB@1<15                                       |
//|   M15:RSI(14).VALUE@1<35                                         |
//|   H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0                            |
//| Indicators: MACD(MAIN|SIGNAL|HIST), BOLL(PCTB|UPPER|LOWER|MID),  |
//|             RSI(VALUE), EMA(CLOSE_MINUS_EMA_PIPS), ATR(VALUE_PIPS)|
//+------------------------------------------------------------------+
#property strict
#property version "1.000"
#property description "Generic condition-string rule engine. Dummy defaults; supply real conditions outside the repo."

#include <Trade\Trade.mqh>

input string InpTrendLong   = "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1>0;H4:MACD(12,26,9).MAIN@1>0";
input string InpTrendShort  = "H4:EMA(50).CLOSE_MINUS_EMA_PIPS@1<0;H4:MACD(12,26,9).MAIN@1<0";
input string InpEntryLong   = "M15:RSI(14).VALUE@1<35;M15:BOLL(20,2).PCTB@1<15";
input string InpEntryShort  = "M15:RSI(14).VALUE@1>65;M15:BOLL(20,2).PCTB@1>85";
input ENUM_TIMEFRAMES InpSignalTimeframe = PERIOD_M15;
input double InpRiskPercent = 0.5;    // % of balance risked per trade
input int    InpAtrPeriod   = 14;
input double InpSlAtrMult   = 2.0;
input double InpTpAtrMult   = 1.0;
input int    InpMaxSpreadPoints = 30; // points, not pips
input long   InpMagic       = 20261219;
input bool   InpEnableLiveTrading = false; // tester always allowed; live needs explicit opt-in

struct Condition
  {
   ENUM_TIMEFRAMES tf;
   string          indicator;
   double          p1;
   double          p2;
   double          p3;
   string          field;
   int             shift;
   string          op;
   double          value;
   int             handle;
  };

Condition g_trendLong[], g_trendShort[], g_entryLong[], g_entryShort[];
CTrade    g_trade;
int       g_atrHandle = INVALID_HANDLE;
datetime  g_lastBarTime = 0;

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

   string rest = Trim(StringSubstr(s, close + 1)); // .FIELD@shift OP value
   if(StringSubstr(rest, 0, 1) != ".")
      return false;
   rest = StringSubstr(rest, 1);

   int opPos = -1;
   for(int i = 0; i < StringLen(rest); i++)
     {
      string ch = StringSubstr(rest, i, 1);
      if(ch == "<" || ch == ">")
        {
         opPos = i;
         break;
        }
     }
   if(opPos <= 0)
      return false;

   string fieldPart = Trim(StringSubstr(rest, 0, opPos));
   c.shift = 1; // closed bar by default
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

bool ParseGroup(const string text, Condition &group[])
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
   double a = 0.0, b = 0.0, d = 0.0;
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
         if(!BufferValue(c.handle, 1, c.shift, a)) return false; // upper
         if(!BufferValue(c.handle, 2, c.shift, b)) return false; // lower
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
      if(!BufferValue(c.handle, 0, c.shift, d)) return false;
      out = d / PipSize();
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
         return false; // history not ready: no trade, never guess
      string op = group[i].op;
      double t = group[i].value;
      bool ok = (op == "<"  && v <  t) ||
                (op == "<=" && v <= t) ||
                (op == ">"  && v >  t) ||
                (op == ">=" && v >= t);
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

bool HasOwnPosition()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(PositionGetString(POSITION_SYMBOL) == _Symbol &&
         PositionGetInteger(POSITION_MAGIC) == InpMagic)
         return true;
     }
   return false;
  }

double NormalizeLots(double lots)
  {
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step > 0.0)
      lots = MathFloor(lots / step) * step;
   return MathMax(minLot, MathMin(maxLot, lots));
  }

bool OpenTrade(const bool isLong)
  {
   double atr;
   if(!BufferValue(g_atrHandle, 0, 1, atr) || atr <= 0.0)
      return false;
   double slDist = atr * InpSlAtrMult;
   double tpDist = atr * InpTpAtrMult;
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickValue <= 0.0 || slDist <= 0.0)
      return false;

   double riskMoney = AccountInfoDouble(ACCOUNT_BALANCE) * InpRiskPercent / 100.0;
   double lossPerLot = slDist / tickSize * tickValue;
   double lots = NormalizeLots(riskMoney / lossPerLot);

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick))
      return false;
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   bool sent;
   if(isLong)
      sent = g_trade.Buy(lots, _Symbol, tick.ask,
                         NormalizeDouble(tick.ask - slDist, digits),
                         NormalizeDouble(tick.ask + tpDist, digits),
                         "RuleEngineEA");
   else
      sent = g_trade.Sell(lots, _Symbol, tick.bid,
                          NormalizeDouble(tick.bid + slDist, digits),
                          NormalizeDouble(tick.bid - tpDist, digits),
                          "RuleEngineEA");
   if(!sent || g_trade.ResultRetcode() != TRADE_RETCODE_DONE)
     {
      Print("Order failed, retcode=", g_trade.ResultRetcode());
      return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
int OnInit()
  {
   if(!ParseGroup(InpTrendLong, g_trendLong) ||
      !ParseGroup(InpTrendShort, g_trendShort) ||
      !ParseGroup(InpEntryLong, g_entryLong) ||
      !ParseGroup(InpEntryShort, g_entryShort))
     {
      Print("Invalid condition set; refusing to start.");
      return INIT_PARAMETERS_INCORRECT;
     }
   g_atrHandle = iATR(_Symbol, InpSignalTimeframe, InpAtrPeriod);
   if(g_atrHandle == INVALID_HANDLE)
      return INIT_FAILED;

   g_trade.SetExpertMagicNumber(InpMagic);
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.SetDeviationInPoints(10);
   Print("RuleEngineEA initialised. Conditions are not logged.");
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   ReleaseGroup(g_trendLong);
   ReleaseGroup(g_trendShort);
   ReleaseGroup(g_entryLong);
   ReleaseGroup(g_entryShort);
   if(g_atrHandle != INVALID_HANDLE)
      IndicatorRelease(g_atrHandle);
  }

void OnTick()
  {
   bool inTester = (bool)MQLInfoInteger(MQL_TESTER);
   if(!inTester && !InpEnableLiveTrading)
      return;

   datetime barTime = iTime(_Symbol, InpSignalTimeframe, 0);
   if(barTime == 0 || barTime == g_lastBarTime)
      return;
   g_lastBarTime = barTime;

   if(HasOwnPosition())
      return; // v0: one position, managed by SL/TP only

   long spread = SymbolInfoInteger(_Symbol, SYMBOL_SPREAD);
   if(spread > InpMaxSpreadPoints)
      return;

   if(EvalGroup(g_trendLong) && EvalGroup(g_entryLong))
      OpenTrade(true);
   else if(EvalGroup(g_trendShort) && EvalGroup(g_entryShort))
      OpenTrade(false);
  }
//+------------------------------------------------------------------+
