//+------------------------------------------------------------------+
//| ImportDukascopy.mq5 — create custom symbol from CSV ticks/bars   |
//| Reads import.cfg (key=value) from MQL5/Files:                     |
//|   SYMBOL=EURUSD_DUKA  BASE=EUR  PROFIT=USD  DIGITS=5             |
//|   TICKS=ticks.csv     BARS=bars.csv                              |
//|   SWAP_LONG=-5.0      SWAP_SHORT=1.0   (points)                  |
//| Writes import.done with aggregate counts. Run via [StartUp]      |
//| Script=ImportDukascopy with ShutdownTerminal=Yes.                |
//+------------------------------------------------------------------+
#property strict
#property version "1.000"
#property script_show_inputs false

string g_diag = "";

string CfgValue(const string text, const string key, const string fallback)
  {
   string lines[];
   int n = StringSplit(text, '\n', lines);
   for(int i = 0; i < n; i++)
     {
      string line = lines[i];
      StringTrimLeft(line);
      StringTrimRight(line);
      int eq = StringFind(line, "=");
      if(eq > 0 && StringSubstr(line, 0, eq) == key)
         return StringSubstr(line, eq + 1);
     }
   return fallback;
  }

string ReadWholeFile(const string name)
  {
   int h = FileOpen(name, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
      return "";
   string text = "";
   while(!FileIsEnding(h))
      text += FileReadString(h) + "\n";
   FileClose(h);
   return text;
  }

void Progress(const string stage)
  {
   int h = FileOpen("import.progress", FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h != INVALID_HANDLE) { FileWriteString(h, stage); FileClose(h); }
   Print("Import stage: ", stage);
  }

bool Chk(const bool result, const string what)
  {
   if(!result)
      g_diag += what + ":" + IntegerToString(GetLastError()) + ";";
   return result;
  }

bool SetupSymbol(const string name, const string base, const string profit,
                 const int digits, const double swapLong, const double swapShort)
  {
   if(!CustomSymbolCreate(name, "Custom\\Dukascopy"))
      Print("CustomSymbolCreate note: ", GetLastError(), " (may already exist)");
   double point = MathPow(10.0, -digits);
   bool ok = true;
   ok &= Chk(CustomSymbolSetString(name, SYMBOL_CURRENCY_BASE, base), "SYMBOL_CURRENCY_BASE");
   ok &= Chk(CustomSymbolSetString(name, SYMBOL_CURRENCY_PROFIT, profit), "SYMBOL_CURRENCY_PROFIT");
   ok &= Chk(CustomSymbolSetString(name, SYMBOL_CURRENCY_MARGIN, base), "SYMBOL_CURRENCY_MARGIN");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_DIGITS, digits), "SYMBOL_DIGITS");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_POINT, point), "SYMBOL_POINT");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_TRADE_TICK_SIZE, point), "SYMBOL_TRADE_TICK_SIZE");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_TRADE_CONTRACT_SIZE, 100000.0), "SYMBOL_TRADE_CONTRACT_SIZE");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_TRADE_CALC_MODE, SYMBOL_CALC_MODE_FOREX), "SYMBOL_TRADE_CALC_MODE");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_TRADE_MODE, SYMBOL_TRADE_MODE_FULL), "SYMBOL_TRADE_MODE");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_CHART_MODE, SYMBOL_CHART_MODE_BID), "SYMBOL_CHART_MODE");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_SPREAD_FLOAT, true), "SYMBOL_SPREAD_FLOAT");
   Chk(CustomSymbolSetDouble(name, SYMBOL_VOLUME_STEP, 0.01), "SYMBOL_VOLUME_STEP");
   Chk(CustomSymbolSetDouble(name, SYMBOL_VOLUME_MAX, 50.0), "SYMBOL_VOLUME_MAX");
   Chk(CustomSymbolSetDouble(name, SYMBOL_VOLUME_MIN, 0.01), "SYMBOL_VOLUME_MIN");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_TRADE_STOPS_LEVEL, 0), "SYMBOL_TRADE_STOPS_LEVEL");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_TRADE_FREEZE_LEVEL, 0), "SYMBOL_TRADE_FREEZE_LEVEL");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_FILLING_MODE,
                                 SYMBOL_FILLING_IOC | SYMBOL_FILLING_FOK), "SYMBOL_FILLING_MODE");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_SWAP_MODE, SYMBOL_SWAP_MODE_POINTS), "SYMBOL_SWAP_MODE");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_SWAP_LONG, swapLong), "SYMBOL_SWAP_LONG");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_SWAP_SHORT, swapShort), "SYMBOL_SWAP_SHORT");
   ok &= Chk(CustomSymbolSetInteger(name, SYMBOL_SWAP_ROLLOVER3DAYS, WEDNESDAY), "SYMBOL_SWAP_ROLLOVER3DAYS");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_MARGIN_INITIAL, 0.0), "SYMBOL_MARGIN_INITIAL");
   ok &= Chk(CustomSymbolSetDouble(name, SYMBOL_MARGIN_MAINTENANCE, 0.0), "SYMBOL_MARGIN_MAINTENANCE");
   if(!SymbolSelect(name, true))
      Print("SymbolSelect failed: ", GetLastError());
   return ok;
  }

long ImportBars(const string name, const string file)
  {
   int h = FileOpen(file, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
     {
      g_diag += "barsfile:" + IntegerToString(GetLastError()) + ";";
      return -1;
     }
   MqlRates rates[];
   ArrayResize(rates, 50000);
   int count = 0;
   long total = 0;
   while(!FileIsEnding(h))
     {
      string line = FileReadString(h);
      if(StringLen(line) < 10)
         continue;
      string p[];
      if(StringSplit(line, ',', p) < 7)
         continue;
      int idx = count++;
      rates[idx].time = (datetime)StringToInteger(p[0]);
      rates[idx].open = StringToDouble(p[1]);
      rates[idx].high = StringToDouble(p[2]);
      rates[idx].low = StringToDouble(p[3]);
      rates[idx].close = StringToDouble(p[4]);
      rates[idx].tick_volume = StringToInteger(p[5]);
      rates[idx].spread = (int)StringToInteger(p[6]);
      rates[idx].real_volume = 0;
      if(count >= 50000)
        {
         int written = CustomRatesUpdate(name, rates);
         if(written < 0)
           {
            g_diag += "rates:" + IntegerToString(GetLastError()) + ";";
            FileClose(h);
            return -1;
           }
         total += written;
         count = 0;
        }
     }
   FileClose(h);
   if(count > 0)
     {
      ArrayResize(rates, count);
      int written = CustomRatesUpdate(name, rates);
      if(written < 0)
        {
         Print("CustomRatesUpdate final failed: ", GetLastError());
         return -1;
        }
      total += written;
     }
   return total;
  }

long ImportTicks(const string name, const string file)
  {
   int h = FileOpen(file, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE)
     {
      g_diag += "ticksfile:" + IntegerToString(GetLastError()) + ";";
      return -1;
     }
   MqlTick ticks[];
   ArrayResize(ticks, 50000);
   int count = 0;
   long total = 0;
   while(!FileIsEnding(h))
     {
      string line = FileReadString(h);
      if(StringLen(line) < 10)
         continue;
      string p[];
      if(StringSplit(line, ',', p) < 5)
         continue;
      long epochMs = StringToInteger(p[0]);
      int idx = count++;
      ticks[idx].time = (datetime)(epochMs / 1000);
      ticks[idx].time_msc = epochMs;
      ticks[idx].bid = StringToDouble(p[1]);
      ticks[idx].ask = StringToDouble(p[2]);
      ticks[idx].last = 0.0;
      ticks[idx].volume = (ulong)MathRound(StringToDouble(p[3]) + StringToDouble(p[4]));
      ticks[idx].flags = TICK_FLAG_BID | TICK_FLAG_ASK;
      if(count >= 50000)
        {
         int written = CustomTicksAdd(name, ticks);
         if(written < 0)
           {
            g_diag += "ticks:" + IntegerToString(GetLastError()) + ";";
            FileClose(h);
            return -1;
           }
         total += written;
         count = 0;
        }
     }
   FileClose(h);
   if(count > 0)
     {
      ArrayResize(ticks, count);
      int written = CustomTicksAdd(name, ticks);
      if(written < 0)
        {
         Print("CustomTicksAdd final failed: ", GetLastError());
         return -1;
        }
      total += written;
     }
   return total;
  }

void OnStart()
  {
   string cfg = ReadWholeFile("import.cfg");
   string name = CfgValue(cfg, "SYMBOL", "EURUSD_DUKA");
   string base = CfgValue(cfg, "BASE", "EUR");
   string profit = CfgValue(cfg, "PROFIT", "USD");
   int digits = (int)StringToInteger(CfgValue(cfg, "DIGITS", "5"));
   string ticksFile = CfgValue(cfg, "TICKS", "ticks.csv");
   string barsFile = CfgValue(cfg, "BARS", "bars.csv");
   double swapLong = StringToDouble(CfgValue(cfg, "SWAP_LONG", "0"));
   double swapShort = StringToDouble(CfgValue(cfg, "SWAP_SHORT", "0"));

   bool ok = SetupSymbol(name, base, profit, digits, swapLong, swapShort);
   Progress("setup-done");
   long bars = ok ? ImportBars(name, barsFile) : -1;
   Progress("bars-done");
   long ticks = (bars >= 0) ? ImportTicks(name, ticksFile) : -1;
   Progress("ticks-done");
   PrintFormat("Import %s: bars=%I64d ticks=%I64d", name, bars, ticks);

   int h = FileOpen("import.done", FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h != INVALID_HANDLE)
     {
      FileWriteString(h, StringFormat("symbol=%s\nbars=%I64d\nticks=%I64d\ndiag=%s\n",
                                      name, bars, ticks, g_diag));
      FileClose(h);
     }
   if(bars < 0 || ticks < 0)
      TerminalClose(1);
  }
