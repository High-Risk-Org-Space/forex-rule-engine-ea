//+------------------------------------------------------------------+
//|                                                  Hourly_Rea .mq4 |
//|                                                                L |
//|                                                               NA |
//+------------------------------------------------------------------+
#property copyright "L"
#property link      "NA"
#property version   "1.05"
#property strict

enum ENUM_USER_DIR
  {
   DIR_BUY  = 1, // 做多 (Buy)
   DIR_SELL = 2  // 做空 (Sell)
  };

//--- 参数面板 ---
input ENUM_USER_DIR   Trade_Direction      = DIR_SELL;   // 交易方向选择 (Buy / Sell)
input double          Trade_Volumn         = 0.01;       // 备用参数(已启用动态手数公式)
input int             Order_Limit          = 6;          // 最大持仓单数控制在6单以内
input double          BB_Deviation         = 2.0;        // 布林带标准差 (澳币用2.0 / 英镑建议2.5~2.8)
input int             Min_Step_Pips        = 0;          // 最小加仓间距大点 (澳币用0 / 英镑建议25~35)
input ENUM_TIMEFRAMES Overall_Factor       = PERIOD_M15; // 大周期过滤 (澳币M15 / 英镑建议H1)
input ENUM_TIMEFRAMES Trade_Factor         = PERIOD_M15; // 交易执行周期 (澳币M15 / 英镑建议H1)
input bool            Empty_On_End_Of_Week = false;      // 周末前是否全平
input int             EOW_Factor           = 5;          // 周末平仓星期几 (5=周五)
input bool            Close_Stale          = false;      // 是否清理超时亏损单
input int             Stale_Factor         = 1440;       // 超时分钟数

double   OP_1_MACD;
double   OP_2_MACD;
double   OP_1_BB;
datetime Starting_Datetime;
datetime Current_Time;
string   Current_Symbol;
int      Trading_Mode = 0;

//+------------------------------------------------------------------+
//| 动态手数公式: =MAX(0.01, ROUNDDOWN(balance/80000, 2))            |
//+------------------------------------------------------------------+
double Get_Dynamic_Lot()
  {
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double lot = MathFloor((balance / 80000.0) * 100.0 + 1e-9) / 100.0;
   if(lot < 0.01) lot = 0.01;

   double min_lot = MarketInfo(Current_Symbol, MODE_MINLOT);
   double max_lot = MarketInfo(Current_Symbol, MODE_MAXLOT);
   if(lot < min_lot) lot = min_lot;
   if(lot > max_lot) lot = max_lot;

   return(NormalizeDouble(lot, 2));
  }

//+------------------------------------------------------------------+
//| 计算标准大点并校验加仓间距                                         |
//+------------------------------------------------------------------+
bool Is_Far_Enough(int cmd, double price)
  {
   if(Min_Step_Pips <= 0) return(true);
   double pip_size = (Digits == 3 || Digits == 5) ? Point * 10.0 : Point;
   double min_dist = Min_Step_Pips * pip_size;

   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
        {
         if(OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102 && OrderType() == cmd)
           {
            if(MathAbs(OrderOpenPrice() - price) < min_dist)
               return(false);
           }
        }
     }
   return(true);
  }

//+------------------------------------------------------------------+
//| Expert initialization function                                   |
//+------------------------------------------------------------------+
int OnInit()
  {
   OP_1_MACD         = iMACD(NULL, Overall_Factor, 5, 13, 1, PRICE_CLOSE, 0, 1);
   OP_2_MACD         = iMACD(NULL, Overall_Factor, 5, 13, 1, PRICE_CLOSE, 0, 2);
   OP_1_BB           = iBands(NULL, Overall_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 0, 1);
   Starting_Datetime = TimeCurrent();
   Current_Symbol    = Symbol();
   Current_Time      = iTime(Current_Symbol, Overall_Factor, 0);

   Trading_Mode = Trade_Direction;

   return(INIT_SUCCEEDED);
  }

void OnDeinit(const int reason) {}

//+------------------------------------------------------------------+
//| 做多逻辑                                                          |
//+------------------------------------------------------------------+
void Buy_Decider()
  {
   double TP_1_MACD = iMACD(Current_Symbol, Trade_Factor, 5, 13, 1, PRICE_CLOSE, 0, 1);
   double TP_1_BB   = iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 1, 1);
   double BB_Lower0 = iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 2, 0);

   if(Current_Symbol_Order_Count() < Order_Limit && TP_1_MACD < 0 && Prev_Order() == false && Bid <= BB_Lower0 && Is_Far_Enough(OP_BUY, Ask))
     {
      int ticket = OrderSend(Current_Symbol, OP_BUY, Get_Dynamic_Lot(), Ask, 10, 0, 0, "123 EA Order", 102, 0, clrBlue);
      if(ticket < 0) Print("Buy OrderSend error: ", GetLastError());
     }
   else if(TP_1_MACD > 0 && Bid >= TP_1_BB)
     {
      Empty();
     }
  }

//+------------------------------------------------------------------+
//| 做空逻辑 (碰布林带上轨 + MACD > 0 开单)                           |
//+------------------------------------------------------------------+
void Sell_Decider()
  {
   double TP_1_MACD = iMACD(Current_Symbol, Trade_Factor, 5, 13, 1, PRICE_CLOSE, 0, 1);
   double TP_1_BB   = iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 2, 1);
   double BB_Upper0 = iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 1, 0);

   if(Current_Symbol_Order_Count() < Order_Limit && TP_1_MACD > 0 && Prev_Order() == false && Ask >= BB_Upper0 && Is_Far_Enough(OP_SELL, Bid))
     {
      int ticket = OrderSend(Current_Symbol, OP_SELL, Get_Dynamic_Lot(), Bid, 10, 0, 0, "123 EA Order", 102, 0, clrRed);
      if(ticket < 0) Print("Sell OrderSend error: ", GetLastError());
     }
   else if(TP_1_MACD < 0 && Ask <= TP_1_BB)
     {
      Empty();
     }
  }

//+------------------------------------------------------------------+
//| 仅平仓逻辑                                                        |
//+------------------------------------------------------------------+
void Non_Trading_Decider()
  {
   if(OrdersTotal() > 0)
     {
      if(Bid >= iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 1, 0))
        {
         for(int i = OrdersTotal() - 1; i >= 0; i--)
           {
            if(OrderSelect(i, SELECT_BY_POS))
              {
               if(OrderType() == OP_BUY && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
                 {
                  if(!OrderClose(OrderTicket(), OrderLots(), Bid, 10, Blue))
                     Print("OrderClose error: ", GetLastError());
                 }
              }
           }
        }
      else if(Ask <= iBands(Current_Symbol, Trade_Factor, 20, BB_Deviation, 0, PRICE_CLOSE, 2, 0))
        {
         for(int i = OrdersTotal() - 1; i >= 0; i--)
           {
            if(OrderSelect(i, SELECT_BY_POS))
              {
               if(OrderType() == OP_SELL && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
                 {
                  if(!OrderClose(OrderTicket(), OrderLots(), Ask, 10, Red))
                     Print("OrderClose error: ", GetLastError());
                 }
              }
           }
         Alert("NON_TRADING_SELL_CLOSE_TRIGGERED_ON", Day());
        }
     }
  }

bool Prev_Order()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderSelect(i, SELECT_BY_POS))
        {
         datetime Current_Trade_Interval = iTime(Current_Symbol, Trade_Factor, 0);
         if(OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102 && OrderOpenTime() >= Current_Trade_Interval)
            return(true);
        }
     }
   return(false);
  }

int Current_Symbol_Order_Count()
  {
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderSelect(i, SELECT_BY_POS))
        {
         if(OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
            count++;
        }
     }
   return(count);
  }

void Empty()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderSelect(i, SELECT_BY_POS))
        {
         if(OrderType() == OP_BUY && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
           {
            if(!OrderClose(OrderTicket(), OrderLots(), Bid, 10, Blue))
               Print("Empty Buy error: ", GetLastError());
           }
         else if(OrderType() == OP_SELL && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
           {
            if(!OrderClose(OrderTicket(), OrderLots(), Ask, 10, Red))
               Print("Empty Sell error: ", GetLastError());
           }
        }
     }
  }

void Close_Stale_Order()
  {
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      if(OrderSelect(i, SELECT_BY_POS))
        {
         if(OrderProfit() > 0) continue;
         if(OrderType() == OP_BUY && TimeCurrent() - OrderOpenTime() > Stale_Factor * 60 && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
           {
            if(!OrderClose(OrderTicket(), OrderLots(), Bid, 10, Blue))
               Print("Close Stale Buy error: ", GetLastError());
           }
         if(OrderType() == OP_SELL && TimeCurrent() - OrderOpenTime() > Stale_Factor * 60 && OrderSymbol() == Current_Symbol && OrderMagicNumber() == 102)
           {
            if(!OrderClose(OrderTicket(), OrderLots(), Ask, 10, Red))
               Print("Close Stale Sell error: ", GetLastError());
           }
        }
     }
  }

void OnTick()
  {
   if(AccountInfoDouble(ACCOUNT_BALANCE) > 0)
     {
      if(AccountInfoDouble(ACCOUNT_MARGIN_FREE) / (AccountInfoDouble(ACCOUNT_BALANCE) + 0.01) < 0.25)
        {
         Empty();
         SendNotification("GET THE FUCK UP, YOUR ACCOUNT BOMB");
         Sleep(5000);
         ExpertRemove();
         return;
        }
     }
   if(Empty_On_End_Of_Week)
     {
      if(DayOfWeek() >= EOW_Factor)
        {
         Empty();
         return;
        }
     }
   if(Current_Time != iTime(Current_Symbol, Overall_Factor, 0))
     {
      OnInit();
      Alert("Ini Time", TimeCurrent());
     }
   switch(Trading_Mode)
     {
      case 1 : Buy_Decider(); break;
      case 2 : Sell_Decider(); break;
      case -1 : Non_Trading_Decider(); break;
      case 0 : break;
     }
   if(Close_Stale == true)
     {
      Close_Stale_Order();
     }
  }
//+------------------------------------------------------------------+
