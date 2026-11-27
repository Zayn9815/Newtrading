import SwiftUI
import SwiftData
import Observation
import QXSignalEngine

// MARK: - Root Signal Session Orchestrator

@MainActor
@Observable
public final class SignalSessionCoordinator {
    public let settingsStore: SettingsStore
    public let browserStore: QuotexBrowserStore
    public let journalCoordinator: JournalGraderCoordinator
    public let researchService: LiveMarketResearchService

    private var generateTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?

    public init(
        settingsStore: SettingsStore,
        browserStore: QuotexBrowserStore,
        journalCoordinator: JournalGraderCoordinator,
        researchService: LiveMarketResearchService
    ) {
        self.settingsStore = settingsStore
        self.browserStore = browserStore
        self.journalCoordinator = journalCoordinator
        self.researchService = researchService

        wireCallbacks()
        startLaunchPrefetch()
    }

    private func wireCallbacks() {
        settingsStore.onConfigChanged = { [weak self] newConfig in
            guard let self else { return }
            self.journalCoordinator.invalidateScheduledForConfigChange(newConfigHash: newConfig.configSnapshotHash)
        }

        browserStore.onActiveSymbolChanged = { [weak self] symbol, _ in
            guard let self else { return }
            self.generateTask?.cancel()
            self.browserStore.isGeneratingSignal = false
            self.browserStore.pinSymbolsForJournal(self.journalCoordinator.openTrackedSymbolIds)
            if !symbol.isOTC {
                let customFeeds = self.settingsStore.customRSSFeeds
                self.prefetchTask?.cancel()
                self.prefetchTask = Task {
                    await self.researchService.prefetchForLivePair(symbol: symbol, customRSSFeeds: customFeeds)
                }
            }
        }

        // Tier-1 Grader: Quotex orders/closed WS frames (works across pair switches)
        browserStore.onOrderClosed = { [weak self] orderId, sym, openDec, closeDec, profitDec, dir, openT, closeT in
            guard let self else { return }
            self.journalCoordinator.handleWSOrderClosed(
                orderId: orderId,
                symbol: sym,
                openPriceDecimal: openDec,
                closePriceDecimal: closeDec,
                profitDecimal: profitDec,
                direction: dir,
                openTime: openT,
                closeTime: closeT
            )
            self.browserStore.pinSymbolsForJournal(self.journalCoordinator.openTrackedSymbolIds)
        }

        // Tier-2 Grader & :00.0 Automatic Deterministic Boundary Evaluation
        browserStore.onClosedBarCommitted = { [weak self] symbolId, _ in
            guard let self else { return }
            let nowNs = MonotonicClock.nowNanoseconds()
            self.journalCoordinator.processAggregatorUpdate(aggregator: self.browserStore.aggregator, monotonicNowNs: nowNs)
            self.browserStore.pinSymbolsForJournal(self.journalCoordinator.openTrackedSymbolIds)

            // If active pair just closed a 1m bar at :00.0, run deterministic evaluation immediately (<5ms)
            if symbolId == self.browserStore.activeSymbol.id {
                self.evaluateAtBoundaryIfReady()
            }
        }

        // Live Pre-Open Spike Monitor during :45-:59
        browserStore.onLiveTickForPreOpenCheck = { [weak self] snapshot in
            guard let self else { return }
            let sec = Int(floor(snapshot.evalServerTime)) % 60
            guard sec >= 45 && sec <= 59 else { return }
            guard let trace = self.browserStore.currentDecisionTrace,
                  trace.symbolId == snapshot.symbol.id,
                  trace.verdict.direction != nil else {
                return
            }
            if let abortReason = SignalPipeline.shouldAbortPreOpenForSpike(snapshot: snapshot, config: self.settingsStore.snapshot) {
                self.browserStore.preOpenAbortReason = abortReason
                self.journalCoordinator.abortScheduledForSpike(symbolId: snapshot.symbol.id, reason: abortReason)
            }
        }
    }

    private func startLaunchPrefetch() {
        prefetchTask = Task {
            await researchService.prefetchCalendarIfNeeded()
        }
    }

    public func handleScenePhaseChanged(_ phase: ScenePhase) {
        browserStore.handleScenePhaseChanged(phase)
        if phase == .active {
            journalCoordinator.beginBackfillGraceWindow()
            journalCoordinator.processAggregatorUpdate(aggregator: browserStore.aggregator)
        }
    }

    public func handleHapticTick(
        evalServerTime: TimeInterval,
        isTradeTabActive: Bool,
        isSheetPresented: Bool,
        isFeedAndClockHealthy: Bool
    ) {
        let hasArmed = (browserStore.currentDecisionTrace?.verdict.direction != nil) && (browserStore.preOpenAbortReason == nil)
        journalCoordinator.evaluateHapticCountdown(
            evalServerTime: evalServerTime,
            hasArmedSignal: hasArmed,
            isForegroundTradeTab: isTradeTabActive,
            isSheetPresented: isSheetPresented,
            isFeedAndClockHealthy: isFeedAndClockHealthy,
            hapticsEnabled: settingsStore.hapticsEnabled
        )
    }

    // MARK: - Generate Signal (Concurrent Bounded Research + 8-Step Pipeline)

    public func triggerManualGenerateSignal() {
        let targetSymbol = browserStore.activeSymbol
        let targetGen = browserStore.activeSymbolGenerationID
        let config = settingsStore.snapshot

        generateTask?.cancel()
        browserStore.isGeneratingSignal = true
        browserStore.preOpenAbortReason = nil

        generateTask = Task { [weak self] in
            guard let self else { return }
            let nowNs = MonotonicClock.nowNanoseconds()
            let evalTime = self.browserStore.aggregator.clockSync.peekEvalServerTime(at: nowNs)

            let research: LiveResearchBundle
            if targetSymbol.isOTC {
                research = .otcBypass
            } else {
                research = await self.researchService.gatherContextForSignal(
                    symbol: targetSymbol,
                    config: config,
                    evalServerTime: evalTime
                )
            }

            guard !Task.isCancelled,
                  self.browserStore.activeSymbol.id == targetSymbol.id,
                  self.browserStore.activeSymbolGenerationID == targetGen else {
                self.browserStore.isGeneratingSignal = false
                return
            }

            self.runPipelineAndPublish(symbol: targetSymbol, config: config, research: research)
            self.browserStore.isGeneratingSignal = false
        }
    }

    private func evaluateAtBoundaryIfReady() {
        let sym = browserStore.activeSymbol
        let config = settingsStore.snapshot
        let nowNs = MonotonicClock.nowNanoseconds()
        guard let snap = browserStore.aggregator.snapshot(for: sym.id, monotonicNowNs: nowNs),
              !snap.bars1M.isEmpty else {
            return
        }
        // Only run automatic :00 evaluation if warmed up (or update HUD cleanly)
        if sym.isOTC {
            runPipelineAndPublish(symbol: sym, config: config, research: .otcBypass)
        } else {
            triggerManualGenerateSignal()
        }
    }

    private func runPipelineAndPublish(
        symbol: CanonicalSymbol,
        config: EngineConfigSnapshot,
        research: LiveResearchBundle
    ) {
        let nowNs = MonotonicClock.nowNanoseconds()
        let wallNow = Date()

        let snapshot = browserStore.aggregator.snapshot(for: symbol.id, monotonicNowNs: nowNs)
            ?? MTFMarketSnapshot(
                symbol: symbol,
                bars1M: [],
                bars5M: [],
                bars10M: [],
                forming1M: nil,
                recentTicks: [],
                latestTick: nil,
                evalServerTime: 0,
                serverTimeOffsetSeconds: 0,
                clockSyncState: .unsynced,
                freshnessTier: .stale(reason: "No live ticks yet"),
                warmupTier: .warmingUp(bars1m: 0),
                requiresLowerChartTimeframe: false,
                awaitingGapBackfill: false,
                pairAgeSeconds: .infinity,
                socketAgeSeconds: .infinity
            )

        let manualRate = Double(config.manualPayoutPercent) / 100.0
        let payoutRes = browserStore.payoutResolver.resolve(
            symbolId: symbol.id,
            expirySeconds: browserStore.quotexExpirySeconds ?? 60,
            monotonicNowNs: nowNs,
            manualEstimateRate: manualRate
        )

        let input = PipelineEvaluationInput(
            snapshot: snapshot,
            config: config,
            payoutResolution: payoutRes,
            plattState: journalCoordinator.plattState(for: symbol.mode),
            calendarShield: research.calendarShield,
            rssHeadlines: research.headlines,
            rssUnverified: research.rssUnverified,
            spotLagSnapshot: research.spotLagSnapshot,
            quotexExpirySeconds: browserStore.quotexExpirySeconds,
            evaluatedAtWall: wallNow,
            monotonicNowNs: nowNs
        )

        let trace = SignalPipeline.evaluate(input)
        browserStore.currentDecisionTrace = trace
        browserStore.preOpenAbortReason = nil

        ForensicLogger.shared.recordLatestDecisionTrace(trace)
        ForensicLogger.shared.updateTelemetryContext { ctx in
            ctx.latestSignalSummary = "\(trace.displayName) \(trace.verdict.label) P=\(String(format: "%.1f%%", trace.calibratedPWin * 100))"
        }

        // Auto-log eligible signals (:45-:59 or anchored :00-:05) into SwiftData Journal
        _ = journalCoordinator.logSignalIfEligible(
            trace: trace,
            symbol: symbol,
            aggregator: browserStore.aggregator
        )
        browserStore.pinSymbolsForJournal(journalCoordinator.openTrackedSymbolIds)
    }
}

// MARK: - App Entry Point (Strict Test-Host Guard + Post-UIApplicationMain Scene Bootstrap)

@main
public struct ConfluenceQXApp: App {
    @Environment(\.scenePhase) private var scenePhase

    private let isRunningTests: Bool
    @State private var session: SignalSessionCoordinator?

    public init() {
        let testHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        self.isRunningTests = testHost

        if testHost {
            // Skip WKWebView, network prefetch, MetricKit, and POSIX crash handlers during XCTest
            return
        }

        // Synchronously prepare Application Support/ForensicLogs & MetricKit + install crash handlers
        // (zero UIView/WKWebView/UIKit gesture allocations before UIApplicationMain!)
        let logger = ForensicLogger.shared
        logger.installNativeCrashAndExceptionHandlers()
        logger.updateFOOMSentinel(lifecycleState: "active")
        MetricKitCollector.shared.startIfNeeded()
    }

    public var body: some Scene {
        WindowGroup {
            if isRunningTests {
                Color.clear
            } else if let session {
                RootTabView(session: session)
                    .modelContainer(session.journalCoordinator.modelContainer)
                    .onChange(of: scenePhase) { _, newPhase in
                        session.handleScenePhaseChanged(newPhase)
                    }
            } else {
                Color.black
                    .ignoresSafeArea()
                    .onAppear {
                        bootstrapSessionIfNeeded()
                    }
            }
        }
    }

    @MainActor
    private func bootstrapSessionIfNeeded() {
        guard session == nil else { return }
        let logger = ForensicLogger.shared
        let settings = SettingsStore()
        let containerResult = JournalContainerFactory.makePersistentContainer(logger: logger)
        let journal = JournalGraderCoordinator(containerResult: containerResult, logger: logger)
        let browser = QuotexBrowserStore(logger: logger, deferNetworkLoad: false)
        let research = LiveMarketResearchService(logger: logger)

        session = SignalSessionCoordinator(
            settingsStore: settings,
            browserStore: browser,
            journalCoordinator: journal,
            researchService: research
        )
    }
}
