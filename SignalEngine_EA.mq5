//+------------------------------------------------------------------+
//|                                             SignalEngine_EA.mq5  |
//|        Multi-strategy Expert Advisor (M5) — backtest-capable     |
//|        Designed for: EURUSD, M5                                  |
//|        Modes: Signal print + (optional) trading                  |
//|                                                                  |
//|  Trading is GATED by two independent locks:                      |
//|    * In Strategy Tester : EnableBacktestTrades                   |
//|    * On Live  / Demo    : EnableLiveTrading                      |
//|  Default config = backtest trades ON, live trades OFF.           |
//+------------------------------------------------------------------+
#property copyright "Signal Engine EA"
#property link      ""
#property version   "1.10"
#property description "Multi-strategy EA: 4 modular strategies + scoring + gated execution."

#include <Trade/Trade.mqh>
#include <Trade/PositionInfo.mqh>

//==================================================================
// INPUTS
//==================================================================
input group  "=== Indicator Settings ==="
input int    InpEMAFastPeriod    = 20;     // EMA fast period
input int    InpEMASlowPeriod    = 50;     // EMA slow period
input int    InpRSIPeriod        = 14;     // RSI period
input int    InpRSIOverbought    = 70;     // RSI overbought level
input int    InpRSIOversold      = 30;     // RSI oversold level

input group  "=== Structure / S&R Settings ==="
input int    InpSwingLookback    = 10;     // S1: number of swings to evaluate
input int    InpSRBars           = 50;     // S2: lookback bars for S&R scan
input int    InpSRProminence     = 3;      // S2: required fractal prominence
input int    InpSRZonePips       = 10;     // S2: distance (pips) to confirm zone

input group  "=== Risk Geometry (used for both signals AND trades) ==="
input int    InpStopLossPips     = 20;     // Stop loss (pips)
input int    InpTakeProfitPips   = 40;     // Take profit (pips)

input group  "=== Engine ==="
input int    InpScoreThreshold   = 4;      // |score| required to fire a signal
input bool   InpVerboseLog       = true;   // Print contradiction warnings

input group  "=== Trading (gated; see safety matrix) ==="
input bool   InpEnableBacktestTrades = true;        // Allow trades in Strategy Tester
input bool   InpEnableLiveTrading    = false;       // Allow trades on Live/Demo accounts
input double InpLots                 = 0.01;        // Order volume (lots)
input long   InpMagicNumber          = 20260503;    // Magic number for this EA's positions
input int    InpSlippagePoints       = 20;          // Max deviation (points) for market orders

//==================================================================
// GLOBAL STATE — handles created once in OnInit, freed in OnDeinit
//==================================================================
int      g_handleEMAFast = INVALID_HANDLE;
int      g_handleEMASlow = INVALID_HANDLE;
int      g_handleRSI     = INVALID_HANDLE;

datetime g_lastBarTime   = 0;       // gate: 1 signal per closed bar
datetime g_lastTradeBar  = 0;       // gate: 1 trade  per closed bar
double   g_pip           = 0.0;     // pip size, adjusted for 3/5 digit brokers

CTrade        g_trade;              // order-execution helper
CPositionInfo g_pos;                // position iterator helper

// Cached last-evaluation result (re-rendered every tick with live price)
struct SignalSnapshot
{
   bool     valid;
   datetime barTime;
   int      s1, s2, s3, s4;
   int      score;
   string   d1, d2, d3, d4;
   string   decision;
   double   entry, sl, tp;
   double   rsi;
};
SignalSnapshot g_last;

//==================================================================
// HELPERS
//==================================================================

//+------------------------------------------------------------------+
//| Pip size — handles 3/5-digit brokers (1 pip = 10 points there)   |
//+------------------------------------------------------------------+
double PipSize()
{
   return ((_Digits == 5 || _Digits == 3) ? 10.0 * _Point : _Point);
}

//+------------------------------------------------------------------+
//| Safe single-buffer copy. Returns false on any failure so the     |
//| caller can degrade gracefully (return neutral score).            |
//+------------------------------------------------------------------+
bool SafeCopyBuffer(int handle, int buffer, int start, int count, double &dst[])
{
   if(handle == INVALID_HANDLE)               return false;
   if(BarsCalculated(handle) < start + count) return false;
   ArraySetAsSeries(dst, true);
   if(CopyBuffer(handle, buffer, start, count, dst) != count) return false;
   return true;
}

//+------------------------------------------------------------------+
//| Safe price-series copy.                                          |
//+------------------------------------------------------------------+
bool SafeCopyHigh(int start, int count, double &dst[])
{
   ArraySetAsSeries(dst, true);
   return (CopyHigh(_Symbol, _Period, start, count, dst) == count);
}
bool SafeCopyLow(int start, int count, double &dst[])
{
   ArraySetAsSeries(dst, true);
   return (CopyLow(_Symbol, _Period, start, count, dst) == count);
}

//==================================================================
// STRATEGY MODULES — each returns an int in its declared range
//==================================================================

//+------------------------------------------------------------------+
//| S1 — Trend Structure (HH/HL or LH/LL).                           |
//| Detects 5-bar fractal swing highs/lows over a generous window,   |
//| then compares the two most recent of each.                       |
//| Range: -2 .. +2                                                  |
//+------------------------------------------------------------------+
int CheckTrendStructure(string &desc)
{
   // Generous window so we are likely to find >= 2 swings each side.
   int window = MathMax(InpSwingLookback * 6, 60);

   double highs[], lows[];
   if(!SafeCopyHigh(1, window, highs) || !SafeCopyLow(1, window, lows))
   {
      desc = "Trend: data error";
      return 0;
   }

   double swingHighs[]; ArraySetAsSeries(swingHighs, true);
   double swingLows[];  ArraySetAsSeries(swingLows,  true);
   int hi = 0, lo = 0;

   // Series-ordered: index 0 == most recent. Need 2 bars on each side.
   for(int i = 2; i < window - 2 && (hi + lo) < InpSwingLookback * 2; i++)
   {
      bool isSwingHigh =
         highs[i] > highs[i-1] && highs[i] > highs[i-2] &&
         highs[i] > highs[i+1] && highs[i] > highs[i+2];
      bool isSwingLow =
         lows[i]  < lows[i-1]  && lows[i]  < lows[i-2] &&
         lows[i]  < lows[i+1]  && lows[i]  < lows[i+2];

      if(isSwingHigh)
      {
         ArrayResize(swingHighs, hi + 1);
         swingHighs[hi++] = highs[i];
      }
      if(isSwingLow)
      {
         ArrayResize(swingLows, lo + 1);
         swingLows[lo++] = lows[i];
      }
   }

   if(hi < 2 || lo < 2)
   {
      desc = "Trend: insufficient swings";
      return 0;
   }

   bool higherHigh = swingHighs[0] > swingHighs[1];
   bool higherLow  = swingLows[0]  > swingLows[1];
   bool lowerHigh  = swingHighs[0] < swingHighs[1];
   bool lowerLow   = swingLows[0]  < swingLows[1];

   if(higherHigh && higherLow) { desc = "Trend: Uptrend (HH/HL)";   return  2; }
   if(lowerHigh  && lowerLow ) { desc = "Trend: Downtrend (LH/LL)"; return -2; }
   desc = "Trend: Neutral";
   return 0;
}

//+------------------------------------------------------------------+
//| S2 — Support / Resistance Zones.                                 |
//| Finds nearest swing high & low (prominence>=N) within last 50    |
//| bars. If price is within InpSRZonePips of one, confirms.         |
//| Range: -2 .. +2                                                  |
//+------------------------------------------------------------------+
int CheckSRZones(string &desc)
{
   int n = InpSRBars;
   int p = MathMax(1, InpSRProminence);

   double highs[], lows[];
   if(!SafeCopyHigh(1, n, highs) || !SafeCopyLow(1, n, lows))
   {
      desc = "SR: data error";
      return 0;
   }

   double price       = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double zoneDist    = InpSRZonePips * g_pip;
   double bestSupport = 0.0;
   double bestResist  = 0.0;

   for(int i = p; i < n - p; i++)
   {
      bool resist  = true;
      bool support = true;
      for(int k = 1; k <= p && (resist || support); k++)
      {
         if(highs[i] <= highs[i-k] || highs[i] <= highs[i+k]) resist  = false;
         if(lows[i]  >= lows[i-k]  || lows[i]  >= lows[i+k]) support = false;
      }
      if(resist && (bestResist == 0.0 || MathAbs(highs[i]-price) < MathAbs(bestResist-price)))
         bestResist  = highs[i];
      if(support && (bestSupport == 0.0 || MathAbs(lows[i]-price) < MathAbs(bestSupport-price)))
         bestSupport = lows[i];
   }

   double dSupp = (bestSupport > 0.0) ? MathAbs(price - bestSupport) : DBL_MAX;
   double dRes  = (bestResist  > 0.0) ? MathAbs(price - bestResist ) : DBL_MAX;

   if(dSupp <= zoneDist && dSupp <= dRes)
   {
      desc = StringFormat("SR Zone: Near Supp (%.5f)", bestSupport);
      return  2;
   }
   if(dRes <= zoneDist && dRes < dSupp)
   {
      desc = StringFormat("SR Zone: Near Res  (%.5f)", bestResist);
      return -2;
   }
   desc = "SR Zone: Neutral";
   return 0;
}

//+------------------------------------------------------------------+
//| S3 — EMA Cross (fast vs slow).                                   |
//| Range: -1 .. +1                                                  |
//+------------------------------------------------------------------+
int CheckEMACross(string &desc)
{
   double fast[], slow[];
   if(!SafeCopyBuffer(g_handleEMAFast, 0, 1, 1, fast) ||
      !SafeCopyBuffer(g_handleEMASlow, 0, 1, 1, slow))
   {
      desc = "EMA: data error";
      return 0;
   }

   if(fast[0] > slow[0]) { desc = "EMA: Bullish (20>50)"; return  1; }
   if(fast[0] < slow[0]) { desc = "EMA: Bearish (20<50)"; return -1; }
   desc = "EMA: Flat";
   return 0;
}

//+------------------------------------------------------------------+
//| S4 — RSI Filter.                                                 |
//| Range: -1 .. +1                                                  |
//+------------------------------------------------------------------+
int CheckRSI(string &desc, double &rsiOut)
{
   double rsi[];
   if(!SafeCopyBuffer(g_handleRSI, 0, 1, 1, rsi))
   {
      desc   = "RSI: data error";
      rsiOut = 0.0;
      return 0;
   }
   rsiOut = rsi[0];

   if(rsi[0] < InpRSIOversold)   { desc = StringFormat("RSI: Oversold (%.1f)",   rsi[0]); return  1; }
   if(rsi[0] > InpRSIOverbought) { desc = StringFormat("RSI: Overbought (%.1f)", rsi[0]); return -1; }
   desc = StringFormat("RSI: Neutral (%.1f)", rsi[0]);
   return 0;
}

//==================================================================
// SCORING ENGINE
//==================================================================
void RecomputeSignal(const datetime barTime)
{
   string d1, d2, d3, d4;
   double rsiVal = 0.0;

   int s1 = CheckTrendStructure(d1);
   int s2 = CheckSRZones(d2);
   int s3 = CheckEMACross(d3);
   int s4 = CheckRSI(d4, rsiVal);

   int score = s1 + s2 + s3 + s4;

   string decision;
   if(score >=  InpScoreThreshold)      decision = "BUY";
   else if(score <= -InpScoreThreshold) decision = "SELL";
   else                                  decision = "NO TRADE";

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double sl = 0.0, tp = 0.0;
   if(decision == "BUY")
   {
      sl = NormalizeDouble(bid - InpStopLossPips   * g_pip, _Digits);
      tp = NormalizeDouble(bid + InpTakeProfitPips * g_pip, _Digits);
   }
   else if(decision == "SELL")
   {
      sl = NormalizeDouble(bid + InpStopLossPips   * g_pip, _Digits);
      tp = NormalizeDouble(bid - InpTakeProfitPips * g_pip, _Digits);
   }

   if(InpVerboseLog)
   {
      // Contradiction = signals point in opposite directions; useful for tuning weights.
      if(s1 > 0 && s4 < 0)
         PrintFormat("[CONTRADICTION] Trend bullish but RSI overbought (%.1f).", rsiVal);
      if(s1 < 0 && s4 > 0)
         PrintFormat("[CONTRADICTION] Trend bearish but RSI oversold (%.1f).",  rsiVal);
      if(s1 > 0 && s2 < 0)
         Print("[CONTRADICTION] Trend bullish but price near resistance.");
      if(s1 < 0 && s2 > 0)
         Print("[CONTRADICTION] Trend bearish but price near support.");
   }

   g_last.valid    = true;
   g_last.barTime  = barTime;
   g_last.s1 = s1; g_last.s2 = s2; g_last.s3 = s3; g_last.s4 = s4;
   g_last.score    = score;
   g_last.d1 = d1; g_last.d2 = d2; g_last.d3 = d3; g_last.d4 = d4;
   g_last.decision = decision;
   g_last.entry    = bid;
   g_last.sl       = sl;
   g_last.tp       = tp;
   g_last.rsi      = rsiVal;

   PrintFormat("[SIGNAL] %s | Score=%+d (S1=%+d S2=%+d S3=%+d S4=%+d) | Bar=%s",
               decision, score, s1, s2, s3, s4,
               TimeToString(barTime, TIME_DATE|TIME_MINUTES));
}

//==================================================================
// CHART COMMENT RENDERER — refreshed every tick
//==================================================================
void RenderComment()
{
   if(!g_last.valid)
   {
      Comment("Signal Engine EA — waiting for first closed bar...");
      return;
   }

   const int W = 26;          // padding for description column
   const int maxAbs = 6;      // 2+2+1+1
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);

   string txt = "=== SIGNAL ENGINE ===\n";
   txt += StringFormat("Symbol: %s  TF: %s\n",
                       _Symbol, EnumToString((ENUM_TIMEFRAMES)_Period));
   txt += StringFormat("Bar: %s\n",
                       TimeToString(g_last.barTime, TIME_DATE|TIME_MINUTES));
   txt += StringFormat("Decision: %s\n", g_last.decision);
   txt += StringFormat("Score: %+d / %d\n\n", g_last.score, maxAbs);

   txt += StringFormat("[S1] %-*s %+d\n", W, g_last.d1, g_last.s1);
   txt += StringFormat("[S2] %-*s %+d\n", W, g_last.d2, g_last.s2);
   txt += StringFormat("[S3] %-*s %+d\n", W, g_last.d3, g_last.s3);
   txt += StringFormat("[S4] %-*s %+d\n\n", W, g_last.d4, g_last.s4);

   if(g_last.decision != "NO TRADE")
   {
      double rr = (double)InpTakeProfitPips / (double)InpStopLossPips;
      int slPips = (g_last.decision == "BUY") ? -InpStopLossPips   :  InpStopLossPips;
      int tpPips = (g_last.decision == "BUY") ?  InpTakeProfitPips : -InpTakeProfitPips;

      txt += StringFormat("Virtual Entry: %.5f\n", g_last.entry);
      txt += StringFormat("Stop Loss:     %.5f  (%+dp)\n", g_last.sl, slPips);
      txt += StringFormat("Take Profit:   %.5f  (%+dp)\n", g_last.tp, tpPips);
      txt += StringFormat("Risk/Reward:   1:%.1f\n",      rr);
   }
   else
   {
      txt += "Virtual Entry: -\n";
      txt += "Stop Loss:     -\n";
      txt += "Take Profit:   -\n";
      txt += "Risk/Reward:   -\n";
   }

   txt += StringFormat("\nLive Bid: %.5f\n", bid);
   txt += "====================";

   Comment(txt);
}

//==================================================================
// TRADING — gated execution layer
//==================================================================

//+------------------------------------------------------------------+
//| Two independent locks: tester needs InpEnableBacktestTrades,     |
//| live/demo needs InpEnableLiveTrading. Either path can be off.    |
//+------------------------------------------------------------------+
bool IsTradingAllowed()
{
   bool inTester = (bool)MQLInfoInteger(MQL_TESTER);
   if(inTester) return InpEnableBacktestTrades;
   return InpEnableLiveTrading;
}

//+------------------------------------------------------------------+
//| Any open position belonging to THIS EA on THIS symbol?           |
//+------------------------------------------------------------------+
bool HasOpenPosition()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      if(!g_pos.SelectByIndex(i))                     continue;
      if(g_pos.Symbol() != _Symbol)                    continue;
      if(g_pos.Magic()  != (long)InpMagicNumber)      continue;
      return true;
   }
   return false;
}

//+------------------------------------------------------------------+
//| Snap requested volume into broker constraints (min/max/step).    |
//+------------------------------------------------------------------+
double NormalizeLots(double lots)
{
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step   = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0.0) step = 0.01;
   double n = MathFloor(lots / step) * step;
   if(n < minLot) n = minLot;
   if(n > maxLot) n = maxLot;
   return NormalizeDouble(n, 2);
}

//+------------------------------------------------------------------+
//| Pick a filling mode the symbol actually supports.                |
//+------------------------------------------------------------------+
ENUM_ORDER_TYPE_FILLING ChooseFillingMode()
{
   long flags = SymbolInfoInteger(_Symbol, SYMBOL_FILLING_MODE);
   if((flags & SYMBOL_FILLING_FOK) != 0) return ORDER_FILLING_FOK;
   if((flags & SYMBOL_FILLING_IOC) != 0) return ORDER_FILLING_IOC;
   return ORDER_FILLING_RETURN;
}

//+------------------------------------------------------------------+
//| Build the human-readable "reasons" string from the snapshot.     |
//+------------------------------------------------------------------+
string BuildReasonsString()
{
   return StringFormat("S1=%+d (%s) | S2=%+d (%s) | S3=%+d (%s) | S4=%+d (%s)",
                       g_last.s1, g_last.d1,
                       g_last.s2, g_last.d2,
                       g_last.s3, g_last.d3,
                       g_last.s4, g_last.d4);
}

//+------------------------------------------------------------------+
//| Open a market order if the snapshot decision is BUY/SELL and all |
//| safety gates pass. Called at most once per closed bar.           |
//+------------------------------------------------------------------+
void TryExecuteTrade()
{
   if(!g_last.valid)                               return;
   if(g_last.decision == "NO TRADE")               return;
   if(g_lastTradeBar == g_last.barTime)            return;   // already acted this bar
   if(!IsTradingAllowed())                         return;
   if(HasOpenPosition())                           return;   // 1 position at a time

   double lots = NormalizeLots(InpLots);
   if(lots <= 0.0)
   {
      Print("[TRADE] Refused: normalized volume <= 0.");
      return;
   }

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double entry, sl, tp;
   bool   ok;
   string note;

   if(g_last.decision == "BUY")
   {
      entry = ask;
      sl    = NormalizeDouble(entry - InpStopLossPips   * g_pip, _Digits);
      tp    = NormalizeDouble(entry + InpTakeProfitPips * g_pip, _Digits);
      note  = StringFormat("SignalEngine BUY score=%+d", g_last.score);
      ok    = g_trade.Buy(lots, _Symbol, 0.0, sl, tp, note);
   }
   else // SELL
   {
      entry = bid;
      sl    = NormalizeDouble(entry + InpStopLossPips   * g_pip, _Digits);
      tp    = NormalizeDouble(entry - InpTakeProfitPips * g_pip, _Digits);
      note  = StringFormat("SignalEngine SELL score=%+d", g_last.score);
      ok    = g_trade.Sell(lots, _Symbol, 0.0, sl, tp, note);
   }

   g_lastTradeBar = g_last.barTime;  // burn the slot whether or not the order succeeded

   if(ok)
   {
      PrintFormat("[TRADE OK] %s %.2f lots @ %.5f  SL=%.5f  TP=%.5f  ticket=%I64u  retcode=%u (%s)",
                  g_last.decision, lots, entry, sl, tp,
                  g_trade.ResultOrder(),
                  g_trade.ResultRetcode(),
                  g_trade.ResultRetcodeDescription());
      PrintFormat("[TRADE OK] Reasons: Score=%+d  %s",
                  g_last.score, BuildReasonsString());
   }
   else
   {
      PrintFormat("[TRADE FAIL] %s %.2f lots @ %.5f  SL=%.5f  TP=%.5f  retcode=%u (%s)",
                  g_last.decision, lots, entry, sl, tp,
                  g_trade.ResultRetcode(),
                  g_trade.ResultRetcodeDescription());
   }
}

//==================================================================
// BACKTEST SUMMARY — fired automatically at end of tester run
//==================================================================
double OnTester()
{
   double trades   = TesterStatistics(STAT_TRADES);
   double wins     = TesterStatistics(STAT_PROFIT_TRADES);
   double losses   = TesterStatistics(STAT_LOSS_TRADES);
   double profit   = TesterStatistics(STAT_PROFIT);
   double maxDD    = TesterStatistics(STAT_EQUITY_DD);
   double maxDDPct = TesterStatistics(STAT_EQUITY_DDREL_PERCENT);
   double pf       = TesterStatistics(STAT_PROFIT_FACTOR);
   double winRate  = (trades > 0) ? (100.0 * wins / trades) : 0.0;

   Print("=========== BACKTEST SUMMARY ===========");
   PrintFormat("Total trades  : %.0f", trades);
   PrintFormat("Wins          : %.0f", wins);
   PrintFormat("Losses        : %.0f", losses);
   PrintFormat("Win rate      : %.2f%%", winRate);
   PrintFormat("Net profit    : %.2f", profit);
   PrintFormat("Profit factor : %.2f", pf);
   PrintFormat("Max drawdown  : %.2f  (%.2f%%)", maxDD, maxDDPct);
   Print("========================================");

   return profit;  // optimization criterion
}

//==================================================================
// MQL5 LIFECYCLE
//==================================================================
int OnInit()
{
   g_pip = PipSize();

   g_handleEMAFast = iMA (_Symbol, _Period, InpEMAFastPeriod, 0, MODE_EMA, PRICE_CLOSE);
   g_handleEMASlow = iMA (_Symbol, _Period, InpEMASlowPeriod, 0, MODE_EMA, PRICE_CLOSE);
   g_handleRSI     = iRSI(_Symbol, _Period, InpRSIPeriod,           PRICE_CLOSE);

   if(g_handleEMAFast == INVALID_HANDLE ||
      g_handleEMASlow == INVALID_HANDLE ||
      g_handleRSI     == INVALID_HANDLE)
   {
      Print("[FATAL] Indicator handle creation failed.");
      return(INIT_FAILED);
   }

   if(InpStopLossPips <= 0 || InpTakeProfitPips <= 0)
   {
      Print("[FATAL] SL/TP pips must be > 0.");
      return(INIT_PARAMETERS_INCORRECT);
   }

   if(StringFind(_Symbol, "EURUSD") < 0 || _Period != PERIOD_M5)
      PrintFormat("[WARN] Designed for EURUSD M5; current = %s %s.",
                  _Symbol, EnumToString((ENUM_TIMEFRAMES)_Period));

   if(InpLots <= 0.0)
   {
      Print("[FATAL] Lots must be > 0.");
      return(INIT_PARAMETERS_INCORRECT);
   }

   g_trade.SetExpertMagicNumber(InpMagicNumber);
   g_trade.SetDeviationInPoints((ulong)MathMax(0, InpSlippagePoints));
   g_trade.SetTypeFilling(ChooseFillingMode());
   g_trade.SetMarginMode();
   g_trade.LogLevel(LOG_LEVEL_ERRORS);

   g_last.valid    = false;
   g_lastBarTime   = 0;
   g_lastTradeBar  = 0;

   bool inTester      = (bool)MQLInfoInteger(MQL_TESTER);
   bool tradingActive = IsTradingAllowed();

   Comment("Signal Engine EA initialized — waiting for first closed bar...");
   PrintFormat("[INIT] Symbol=%s TF=%s Pip=%.5f Threshold=%d Magic=%I64d",
               _Symbol, EnumToString((ENUM_TIMEFRAMES)_Period),
               g_pip, InpScoreThreshold, InpMagicNumber);
   PrintFormat("[INIT] Mode=%s | BacktestTrades=%s | LiveTrading=%s | TradingActive=%s | Lots=%.2f",
               (inTester ? "TESTER" : "LIVE/DEMO"),
               (InpEnableBacktestTrades ? "ON" : "OFF"),
               (InpEnableLiveTrading    ? "ON" : "OFF"),
               (tradingActive           ? "YES" : "NO  (signals only)"),
               InpLots);

   if(!inTester && InpEnableLiveTrading)
      Print("[WARN] LIVE TRADING IS ENABLED. Real orders will be sent on this account.");

   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   if(g_handleEMAFast != INVALID_HANDLE) IndicatorRelease(g_handleEMAFast);
   if(g_handleEMASlow != INVALID_HANDLE) IndicatorRelease(g_handleEMASlow);
   if(g_handleRSI     != INVALID_HANDLE) IndicatorRelease(g_handleRSI);
   g_handleEMAFast = INVALID_HANDLE;
   g_handleEMASlow = INVALID_HANDLE;
   g_handleRSI     = INVALID_HANDLE;
   Comment("");
}

void OnTick()
{
   datetime currentBar = iTime(_Symbol, _Period, 0);
   if(currentBar == 0) return;

   // Re-evaluate strategies only once per closed bar, then attempt
   // execution (the trade gate also enforces 1 trade per closed bar).
   if(currentBar != g_lastBarTime)
   {
      g_lastBarTime = currentBar;
      RecomputeSignal(currentBar);
      TryExecuteTrade();
   }

   // Comment refreshes every tick so live bid stays current.
   RenderComment();
}
//+------------------------------------------------------------------+
