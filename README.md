# Signal Engine EA (MT5)

A multi-strategy Expert Advisor for MetaTrader 5. It runs four modular
strategies on every closed candle, sums their weighted scores, prints the
decision to the chart, and — when explicitly enabled — opens a single
market order per signal.

- **Symbol:** EURUSD
- **Timeframe:** M5
- **Cadence:** Max 1 evaluation **and** max 1 trade per closed candle
- **Order management:** 1 open position at a time, identified by `MagicNumber`
- **Defaults:** Trading is **ON in Strategy Tester**, **OFF on Live/Demo**

## Safety Matrix — when does the EA actually send orders?

The EA refuses to trade unless **both** the runtime context and the
matching switch agree:

| Runtime context     | `EnableBacktestTrades` | `EnableLiveTrading` | Sends orders? |
|---------------------|:----------------------:|:-------------------:|:-------------:|
| Strategy Tester     | **true** (default)     | any                 | **YES**       |
| Strategy Tester     | false                  | any                 | NO (signals only) |
| Live / Demo account | any                    | **true**            | **YES**       |
| Live / Demo account | any                    | false (default)     | NO (signals only) |

The decision is made in `IsTradingAllowed()` using
`MQLInfoInteger(MQL_TESTER)`. There is no third path — if neither switch
matches the runtime, only signals are printed.

---

## Module-by-Module Explanation

### `OnInit` / `OnDeinit`
Indicator handles for EMA(20), EMA(50), and RSI(14) are created **once** in
`OnInit` and stored in globals. `OnDeinit` releases each handle and clears the
chart comment — no leaked indicators on chart-switch or recompile.
`OnInit` also configures `CTrade` (magic, deviation, filling mode) and prints
the active **safety matrix** so the journal makes the runtime mode obvious.

### Trading layer (`IsTradingAllowed` / `HasOpenPosition` / `TryExecuteTrade`)
- `IsTradingAllowed()` returns `true` only when the right switch matches the
  runtime (see the Safety Matrix above).
- `HasOpenPosition()` walks `PositionsTotal()` and matches both `_Symbol`
  **and** `MagicNumber`, so manual trades and other EAs are ignored.
- `TryExecuteTrade()` opens **one** market order per closed candle:
  - `BUY`  → `entry = ask`, `SL = entry − 20p`, `TP = entry + 40p`
  - `SELL` → `entry = bid`, `SL = entry + 20p`, `TP = entry − 40p`
  - Volume is normalized to the symbol's min/max/step.
  - Result, ticket, retcode, and reason breakdown go to the Experts journal.

### `OnTester()` — backtest summary
Auto-fired at the end of every Strategy Tester run. Pulls
`STAT_TRADES`, `STAT_PROFIT_TRADES`, `STAT_LOSS_TRADES`, `STAT_PROFIT`,
`STAT_PROFIT_FACTOR`, `STAT_EQUITY_DD`, and `STAT_EQUITY_DDREL_PERCENT`
from `TesterStatistics()` and prints a clean block. Returns net profit so
you can use it as the optimization criterion.

### `S1 — CheckTrendStructure()` → `int [-2..+2]`
Scans the last ~60 closed bars for **5-bar fractal** swing highs and lows.
Compares the two most recent of each: `HH && HL → +2 (uptrend)`,
`LH && LL → -2 (downtrend)`, otherwise `0`.

### `S2 — CheckSRZones()` → `int [-2..+2]`
Walks the last 50 bars and keeps any swing point with **prominence ≥ 3** on
both sides as a candidate S/R level. Picks the nearest support and nearest
resistance to current price; if either is within `InpSRZonePips`, returns
`+2` (near support) or `-2` (near resistance).

### `S3 — CheckEMACross()` → `int [-1..+1]`
Reads buffer `0` of the EMA(20) and EMA(50) handles for the last closed bar.
`fast > slow → +1`, `fast < slow → -1`, equal → `0`.

### `S4 — CheckRSI()` → `int [-1..+1]`
Reads RSI(14) on the last closed bar. `<30 → +1`, `>70 → -1`, else `0`.
Returns the raw RSI value too so the renderer can show it.

### `RecomputeSignal()` — Scoring Engine
Sums `s1 + s2 + s3 + s4` (range `-6..+6`). Decision rule:

| Score | Decision   |
|------:|------------|
| `≥ +4` | `BUY`     |
| `≤ -4` | `SELL`    |
| else  | `NO TRADE` |

Computes virtual entry (current bid), SL (`±20p`), TP (`±40p`), R/R `1:2`.
Logs **contradictions** (e.g., bullish trend but overbought RSI) to the
Experts journal so you can tune weights later.

### `RenderComment()`
Re-renders the chart comment **every tick** with the cached snapshot plus
the live bid. Exactly matches the template in the spec:

```
=== SIGNAL ENGINE ===
Symbol: EURUSD  TF: PERIOD_M5
Bar: 2026.05.03 07:05
Decision: BUY
Score: +5 / 6

[S1] Trend: Uptrend (HH/HL)    +2
[S2] SR Zone: Near Supp ...    +2
[S3] EMA: Bullish (20>50)      +1
[S4] RSI: Neutral (52.3)        0

Virtual Entry: 1.08450
Stop Loss:     1.08250  (-20p)
Take Profit:   1.08850  (+40p)
Risk/Reward:   1:2.0

Live Bid: 1.08453
====================
```

### `SafeCopyBuffer` / `SafeCopyHigh` / `SafeCopyLow`
Centralised guards for `CopyBuffer` / `CopyHigh` / `CopyLow`. They check
`BarsCalculated()` and the returned count, and propagate failure as `false`
so each strategy can degrade to a neutral `0` instead of crashing.

### `PipSize()`
Returns `10 * _Point` on 3/5-digit brokers, otherwise `_Point`. Used
everywhere SL/TP/zone math touches "pips".

---

## MT5 Install Steps

1. Open MetaTrader 5.
2. Menu **File → Open Data Folder**. A file explorer window opens.
3. Navigate to `MQL5 / Experts /`.
4. Copy `SignalEngine_EA.mq5` into that folder.
5. Back in MT5, open **Navigator** (`Ctrl+N`) → **Expert Advisors**, right-click → **Refresh**.
6. Right-click `SignalEngine_EA` → **Modify** to open MetaEditor, then press **F7** to compile. You should see *0 errors, 0 warnings*.
7. Open a **EURUSD M5** chart.
8. Drag `SignalEngine_EA` from the Navigator onto the chart.
9. In the dialog:
   - **Common** tab → enable **Allow Algo Trading** only if you intend to send live orders (and only after also setting `EnableLiveTrading = true`).
   - **Inputs** tab → adjust parameters as needed. Defaults are tuned for EURUSD M5 with `Lots = 0.01`.
10. The chart shows `Signal Engine EA initialized — waiting for first closed bar...`
11. Open **View → Toolbox → Experts** to watch the journal output.

> No DLLs, no libraries, no WebRequest URLs. Nothing to allow in Tools → Options.

## Running a Backtest

1. **View → Strategy Tester** (`Ctrl+R`).
2. Settings:
   - Expert: `SignalEngine_EA`
   - Symbol: `EURUSD` · Period: `M5`
   - Modeling: `Every tick based on real ticks` (most realistic) or `1 minute OHLC` (fastest)
   - Date range: pick at least a few months for a meaningful win-rate sample.
3. **Inputs** tab → keep defaults (`EnableBacktestTrades = true`, `EnableLiveTrading = false`) so you can never accidentally fire live orders.
4. **Start** → at the end of the run, the **Journal** tab will contain the auto-printed summary:

   ```
   =========== BACKTEST SUMMARY ===========
   Total trades  : 87
   Wins          : 49
   Losses        : 38
   Win rate      : 56.32%
   Net profit    : 142.30
   Profit factor : 1.45
   Max drawdown  : 38.20  (3.82%)
   ========================================
   ```

5. Each individual trade prints `[TRADE OK] BUY 0.01 lots @ 1.08450 SL=... TP=... ticket=... retcode=10009 (Done)` together with the score breakdown, so you can audit every entry against the chart.

## Going Live (read this twice)

The default config will **not** trade on a live or demo account. To enable it:

1. Set `InpEnableLiveTrading = true` in the EA inputs.
2. In the chart's EA dialog, **Common** tab, tick **Allow Algo Trading**.
3. Make sure the global **Algo Trading** button in the MT5 toolbar is also on.
4. Watch the journal for `[WARN] LIVE TRADING IS ENABLED. Real orders will be sent on this account.` — if you don't see it, live trading is **not** active.

---

## v2 Roadmap

1. **News Filter**
   Block evaluation in a configurable window around high-impact news. Pull
   the calendar via MT5's built-in `CalendarValueHistory()` (no external
   API), filter by currency = EUR/USD and importance ≥ medium.

2. **ATR-Based SL/TP**
   Replace the fixed-pip geometry with `SL = entry ± k1 * ATR(14)` and
   `TP = entry ± k2 * ATR(14)`. Adapts to current volatility and keeps the
   R/R configurable independently.

3. **Multi-Timeframe Confluence**
   Add a higher-timeframe (H1) trend confirmation as a fifth strategy:
   only allow `BUY` when H1 EMA(50) slope is up, only allow `SELL` when
   it slopes down. Effectively a *gate* on top of the score.

4. **Optional extras**
   - CSV journaling of every signal for backtest parity analysis.
   - On-chart arrows for past virtual signals.
   - Parameter-set file (`.set`) tuned per-symbol.
   - Trailing stop / break-even after `+1R`.
   - Per-day max-trade and max-drawdown circuit breakers.
