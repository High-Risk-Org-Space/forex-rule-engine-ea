//+------------------------------------------------------------------+
//| HourlyReaEA.mq5                                                  |
//| MT5 port of the Hourly_Rea MQL4 reference EA, two variants:      |
//|  0 faithful: fixed direction, BB touch + MACD sign entry,        |
//|    opposite-band exit, no stop-loss, dynamic lot balance/80000, |
//|    margin bomb guard. Reproduces the original behaviour.        |
//|  1 guarded: both directions with H1 MACD trend filter (buy dips  |
//|    in uptrend, sell rallies in downtrend), 15-pip add spacing,  |
//|    2xATR stop per order, mid-band exit, 2% basket loss cap.     |
//+------------------------------------------------------------------+
#property copyright "L"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>

enum ReaVariant { REA_FAITHFUL = 0, REA_GUARDED = 1 };
enum ReaDirection { REA_BUY = 1, REA_SELL = 2 };

input ReaVariant   InpVariant         = REA_FAITHFUL;
input ReaDirection InpDirection       = REA_SELL;  // faithful only
input int          InpOrderLimit      = 6;
input double       InpBBDeviation     = 2.0;
input int          InpMinStepPips     = 0;         // faithful spacing
input ENUM_TIMEFRAMES InpTradeTF      = PERIOD_M15;
input bool         InpEmptyEndOfWeek  = false;
input int          InpEOWDay          = 5;         // Friday
input bool         InpCloseStale      = false;
input int          InpStaleMinutes    = 1440;
// Guarded variant parameters
input int          InpGuardedStepPips = 15;
input double       InpGuardedSlAtr    = 2.0;
input double       InpBasketLossPct   = 2.0;       // % of equity
input double       InpCommissionPerLotPerSide = 0.0; // simulated, tester only

CTrade   g_trade;
int      g_macdHandle = INVALID_HANDLE;
int      g_bandsHandle = INVALID_HANDLE;
int      g_macdH1Handle = INVALID_HANDLE;
int      g_atrHandle = INVALID_HANDLE;
datetime g_lastEntryBar = 0;
datetime g_cooldownUntil = 0;
double   g_peakEquity = 0.0;
double   g_maxDD = 0.0;

double BufferValue(const int handle, const int buffer, const int shift)
  {
   double v[1];
   if(handle == INVALID_HANDLE || CopyBuffer(handle, buffer, shift, 1, v) != 1)
      return(EMPTY_VALUE);
   return(v[0]);
  }

int OwnCount(const int typeFilter = -1)
  {
   int n = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102)
         continue;
      if(typeFilter >= 0 && (int)PositionGetInteger(POSITION_TYPE) != typeFilter)
         continue;
      n++;
     }
   return(n);
  }

double DynamicLot()
  {
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double lot = MathFloor((balance / 80000.0) * 100.0 + 1e-9) / 100.0;
   if(lot < 0.01) lot = 0.01;
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step > 0.0) lot = MathFloor(lot / step) * step;
   return(NormalizeDouble(MathMax(minLot, MathMin(maxLot, lot)), 2));
  }

bool FarEnough(const bool isLong, const double price, const int stepPips)
  {
   if(stepPips <= 0) return(true);
   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double pip = (digits == 3 || digits == 5) ? _Point * 10.0 : _Point;
   double minDist = stepPips * pip;
   int wantType = isLong ? POSITION_TYPE_BUY : POSITION_TYPE_SELL;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102 ||
         (int)PositionGetInteger(POSITION_TYPE) != wantType)
         continue;
      if(MathAbs(PositionGetDouble(POSITION_PRICE_OPEN) - price) < minDist)
         return(false);
     }
   return(true);
  }

void CloseAllOwn()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102)
         continue;
      g_trade.PositionClose(ticket);
     }
  }

double OwnFloating()
  {
   double sum = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102)
         continue;
      sum += PositionGetDouble(POSITION_PROFIT) +
             PositionGetDouble(POSITION_SWAP);
     }
   return(sum);
  }

bool OpenOrder(const bool isLong, const double slDistance)
  {
   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return(false);
   double price = isLong ? tick.ask : tick.bid;
   double sl = 0.0;
   if(slDistance > 0.0)
     {
      int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
      sl = NormalizeDouble(isLong ? price - slDistance
                                  : price + slDistance, digits);
     }
   bool ok = isLong ? g_trade.Buy(DynamicLot(), _Symbol, price, sl, 0.0,
                                  "123 EA Order")
                    : g_trade.Sell(DynamicLot(), _Symbol, price, sl, 0.0,
                                   "123 EA Order");
   if(ok) g_lastEntryBar = iTime(_Symbol, InpTradeTF, 0);
   return(ok);
  }

int OnInit()
  {
   g_trade.SetExpertMagicNumber(102);
   g_trade.SetDeviationInPoints(10);
   g_macdHandle = iMACD(_Symbol, InpTradeTF, 5, 13, 1, PRICE_CLOSE);
   g_bandsHandle = iBands(_Symbol, InpTradeTF, 20, 0, InpBBDeviation,
                          PRICE_CLOSE);
   g_macdH1Handle = iMACD(_Symbol, PERIOD_H1, 5, 13, 1, PRICE_CLOSE);
   g_atrHandle = iATR(_Symbol, InpTradeTF, 14);
   if(g_macdHandle == INVALID_HANDLE || g_bandsHandle == INVALID_HANDLE ||
      g_macdH1Handle == INVALID_HANDLE || g_atrHandle == INVALID_HANDLE)
      return(INIT_FAILED);
   g_peakEquity = AccountInfoDouble(ACCOUNT_EQUITY);
   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason)
  {
   int wins = 0, losses = 0, deals = 0;
   double grossWin = 0.0, grossLoss = 0.0, simCommission = 0.0;
   if(HistorySelect(0, TimeCurrent()))
     {
      for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
        {
         ulong ticket = HistoryDealGetTicket(i);
         if(ticket == 0 || HistoryDealGetInteger(ticket, DEAL_MAGIC) != 102)
            continue;
         deals++;
         simCommission += HistoryDealGetDouble(ticket, DEAL_VOLUME) *
                          InpCommissionPerLotPerSide;
         if(HistoryDealGetInteger(ticket, DEAL_ENTRY) != DEAL_ENTRY_OUT)
            continue;
         double profit = HistoryDealGetDouble(ticket, DEAL_PROFIT) +
                         HistoryDealGetDouble(ticket, DEAL_SWAP);
         if(profit > 0.0) { wins++; grossWin += profit; }
         else if(profit < 0.0) { losses++; grossLoss += profit; }
        }
     }
   double pf = (grossLoss < 0.0) ? grossWin / MathAbs(grossLoss) : 0.0;
   if(InpCommissionPerLotPerSide > 0.0)
      PrintFormat("SIM_COMMISSION_TOTAL=%.2f", simCommission);
   PrintFormat("STATS wins=%d losses=%d grossWin=%.2f grossLoss=%.2f "
               "pf=%.2f maxDD=%.2f deals=%d endEquity=%.2f open=%d "
               "floating=%.2f",
               wins, losses, grossWin, grossLoss, pf, g_maxDD, deals,
               AccountInfoDouble(ACCOUNT_EQUITY), OwnCount(),
               OwnFloating());
  }

void CloseStale()
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102)
         continue;
      if(PositionGetDouble(POSITION_PROFIT) > 0.0) continue;
      if(TimeCurrent() - (datetime)PositionGetInteger(POSITION_TIME) >
         InpStaleMinutes * 60)
         g_trade.PositionClose(ticket);
     }
  }

// Original MQL4 Prev_Order(): true only while an own position opened in
// the current Trade_Factor bar is still open. If that position closes
// within the same bar, the original may enter again on the same bar.
bool PrevOrder()
  {
   datetime barStart = iTime(_Symbol, InpTradeTF, 0);
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         PositionGetInteger(POSITION_MAGIC) != 102)
         continue;
      if((datetime)PositionGetInteger(POSITION_TIME) >= barStart)
         return(true);
     }
   return(false);
  }

void OnTick()
  {
   // Faithful: margin-bomb guard first, as in the original OnTick().
   if(InpVariant == REA_FAITHFUL)
     {
      double balance = AccountInfoDouble(ACCOUNT_BALANCE);
      if(balance > 0.0 &&
         AccountInfoDouble(ACCOUNT_MARGIN_FREE) / (balance + 0.01) < 0.25)
        {
         CloseAllOwn();
         Print("Margin bomb guard: closed all, EA removed.");
         ExpertRemove();
         return;
        }
     }
   double equity = AccountInfoDouble(ACCOUNT_EQUITY);
   if(equity > g_peakEquity) g_peakEquity = equity;
   if(g_peakEquity - equity > g_maxDD) g_maxDD = g_peakEquity - equity;

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick)) return;
   double macd = BufferValue(g_macdHandle, 0, 1);
   double upper1 = BufferValue(g_bandsHandle, 1, 1);
   double mid1 = BufferValue(g_bandsHandle, 0, 1);
   double lower1 = BufferValue(g_bandsHandle, 2, 1);
   double upper0 = BufferValue(g_bandsHandle, 1, 0);
   double lower0 = BufferValue(g_bandsHandle, 2, 0);
   if(macd == EMPTY_VALUE || upper1 == EMPTY_VALUE ||
      lower1 == EMPTY_VALUE || upper0 == EMPTY_VALUE ||
      lower0 == EMPTY_VALUE)
      return;

   if(InpEmptyEndOfWeek)
     {
      MqlDateTime dt;
      TimeToStruct(TimeCurrent(), dt);
      if(dt.day_of_week >= InpEOWDay)
        {
         CloseAllOwn();
         return;
        }
     }
   // Faithful runs Close_Stale after the decider, as in the original;
   // guarded keeps its existing order.
   if(InpVariant != REA_FAITHFUL && InpCloseStale) CloseStale();

   bool enteredThisBar = (g_lastEntryBar == iTime(_Symbol, InpTradeTF, 0));

   if(InpVariant == REA_FAITHFUL)
     {
      if(InpDirection == REA_BUY)
        {
         if(OwnCount() < InpOrderLimit && macd < 0.0 && !PrevOrder() &&
            tick.bid <= lower0 && FarEnough(true, tick.ask, InpMinStepPips))
            OpenOrder(true, 0.0);
         else if(macd > 0.0 && tick.bid >= upper1)
            CloseAllOwn();
        }
      else
        {
         if(OwnCount() < InpOrderLimit && macd > 0.0 && !PrevOrder() &&
            tick.ask >= upper0 && FarEnough(false, tick.bid, InpMinStepPips))
            OpenOrder(false, 0.0);
         else if(macd < 0.0 && tick.ask <= lower1)
            CloseAllOwn();
        }
      if(InpCloseStale) CloseStale();
      return;
     }

   // Guarded variant
   if(OwnCount() > 0 && OwnFloating() <
      -InpBasketLossPct / 100.0 * equity)
     {
      CloseAllOwn();
      g_cooldownUntil = TimeCurrent() + 24 * 3600;
      return;
     }
   // Mid-band exit per direction
   if(OwnCount(POSITION_TYPE_BUY) > 0 && tick.bid >= mid1 && macd > 0.0)
      CloseAllOwn();
   else if(OwnCount(POSITION_TYPE_SELL) > 0 && tick.ask <= mid1 &&
           macd < 0.0)
      CloseAllOwn();
   if(TimeCurrent() < g_cooldownUntil || enteredThisBar ||
      OwnCount() >= InpOrderLimit)
      return;
   double macdH1 = BufferValue(g_macdH1Handle, 0, 1);
   double atr = BufferValue(g_atrHandle, 0, 1);
   if(macdH1 == EMPTY_VALUE || atr == EMPTY_VALUE || atr <= 0.0)
      return;
   double slDist = InpGuardedSlAtr * atr;
   if(macdH1 > 0.0 && macd < 0.0 && tick.bid <= lower0 &&
      OwnCount(POSITION_TYPE_SELL) == 0 &&
      FarEnough(true, tick.ask, InpGuardedStepPips))
      OpenOrder(true, slDist);
   else if(macdH1 < 0.0 && macd > 0.0 && tick.ask >= upper0 &&
           OwnCount(POSITION_TYPE_BUY) == 0 &&
           FarEnough(false, tick.bid, InpGuardedStepPips))
      OpenOrder(false, slDist);
  }
//+------------------------------------------------------------------+
