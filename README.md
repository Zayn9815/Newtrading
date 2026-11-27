# Confluence QX (iOS)

Native iOS 17+ (Swift 6 + SwiftUI) read-only short-timeframe signal terminal for Quotex Live and OTC markets, with zero third-party app dependencies.

## Architecture
- **`Packages/QXSignalEngine`** (Pure Foundation, Swift 6):
  - `CanonicalSymbol` / `SymbolNormalizer`, Socket.IO v4 binary-safe `QuotexStreamParser`, 3-tier `PayoutResolver`.
  - Per-symbol isolated `MTFCandleAggregator` (1M/5M/10M) with `ContinuousClock` sync, instant 1m backfill roll-up, and soft-cap LRU pinning.
  - `ForexFactoryParser`, non-actor `RSSFeedParser`, `BinanceKline` spot-lag evaluator, DST-safe IANA session quality.
  - Quant math (R/S Hurst + Anis-Lloyd-Peters, `ER_10`, `CI_14`, overflow-safe Platt calibration with Armijo Newton & 1D `B`-refit, EV, Brier score).
  - Ordered 8-step short-circuiting `SignalPipeline` with Live/OTC directional voters and direction-aware behavioral gates.
- **`Packages/QXCrashSignal`** (Pure C11, default `_DARWIN_C_SOURCE`):
  - Async-signal-safe POSIX crash capture on a 128 KB `sigaltstack`, LiveContainer-safe Mach-O `LC_UUID`/ASLR slide cache, `CLOCK_MONOTONIC_RAW`, boot UUID, and memory footprint helpers.
- **`ConfluenceQX`** (SwiftUI + WebKit + SwiftData + MetricKit):
  - Persistent `WKWebView` outside `TabView` with passive FIFO WebSocket mirror, Safari UA parity, and OAuth popup support.
  - 3-state Liquid Glass HUD (`≤48pt` pill, `≤108pt` compact strip, detail sheet) with `≥140pt` bottom clearance.
  - Automated 3-section SwiftData (`JournalSchemaV1`) Live Journal with integer-pip precision, Tier-1 WS + Tier-2 candle grading, manual override locks, and stratified Live/OTC Platt calibration.
  - Forensic Log Analyzer with rolling JSONL logs, FOOM sentinel, 150 KB Antigravity Markdown digest, and lazy `ShareLink` export.

## Build & Test (CI)
GitHub Actions (`.github/workflows/build-ipa.yml`) runs on `macos-15`:
1. `swift test --package-path Packages/QXSignalEngine`
2. `xcodegen generate`
3. `xcodebuild test` on iOS Simulator (`ConfluenceQXTests`)
4. Unsigned Release `iphoneos` build packaged as `ConfluenceQX.ipa` (sideload / LiveContainer safe, zero entitlements).
