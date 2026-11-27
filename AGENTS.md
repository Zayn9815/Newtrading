# Confluence QX — Agent & Engineering Rules (`AGENTS.md`)

## Hard Boundaries
- **Identity:** Display Name `Confluence QX`, Bundle ID `com.zayn9815.confluenceqx`, iOS 17+ iPhone-only (`TARGETED_DEVICE_FAMILY: "1"`).
- **Read-Only Analysis Only:** Never automate order clicks, brokerage mutations, or store trading private keys.
- **Zero Third-Party App/SPM Dependencies:** Apple SDK frameworks and pure C/POSIX only across `ConfluenceQX`, `Packages/QXSignalEngine`, and `Packages/QXCrashSignal`.
- **Sideload / LiveContainer Safety:** Single static binary, zero extensions/widgets/`.entitlements`, no `WKAppBoundDomains`, `UserDefaults` keys prefixed `"qx.v1."`, bundle ID derived dynamically.

## Concurrency, Clocks & Persistence
- Swift 6 strict concurrency (`complete`) across all targets.
- Ban `ProcessInfo.processInfo.systemUptime` and `SuspendingClock`; use `ContinuousClock` in Swift and `CLOCK_MONOTONIC_RAW` in C.
- `WKNavigationDelegate`/`WKUIDelegate`/`WKScriptMessageHandler` conform on `@MainActor` via `WeakScriptMessageHandler`; unregister in explicit `@MainActor func teardown()` (never `nonisolated deinit`).
- SwiftData `JournalSchemaV1`: `@MainActor` single-writer via `modelContainer.mainContext`, primitive-only `#Predicate` columns, zero `await` between dedup fetch and `save()`, resilient quarantine+retry+in-memory fallback (never `fatalError()`).
- In `QXCrashSignal.c`, do NOT define `_POSIX_C_SOURCE` or `_XOPEN_SOURCE` (keep default `_DARWIN_C_SOURCE`); keep `_Atomic` globals `static` inside `.c` only.

## Causality, Hygiene & Verification
- Historical backfill (`ingestHistoricalBackfill`) never mutates live clock sync or freshness; closed candles require `isClosed && closeTime <= evalServerTime`.
- Redact all secrets/tokens/balances via `LogRedactor` BEFORE truncation or disk persistence.
- `project.yml` owns `info.properties:` (`NSAppTransportSecurity` + `GIT_COMMIT_SHA: "$(GIT_COMMIT_SHA)"`).
- `ConfluenceQXApp` skips `WKWebView`, prefetch, MetricKit, and POSIX handlers when `XCTestConfigurationFilePath` is set.
- Verify zero stubs/TODOs, `swift test --package-path Packages/QXSignalEngine`, `xcodebuild test`, and unsigned `ConfluenceQX.ipa` packaging before shipping.
