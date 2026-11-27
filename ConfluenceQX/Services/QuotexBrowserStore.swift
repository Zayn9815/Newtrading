import Foundation
import SwiftUI
import UIKit
@preconcurrency import WebKit
import QXSignalEngine

// MARK: - Persistent WKWebView Subclass (Tab-Safe First Responder)

public final class QXPersistentWebView: WKWebView {
    public var allowFocusForTradeTab: Bool = true

    public override var canBecomeFirstResponder: Bool {
        guard allowFocusForTradeTab else { return false }
        return super.canBecomeFirstResponder
    }
}

// MARK: - @MainActor Weak Script Message Proxy (Swift 6 Safe)

@MainActor
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: QuotexBrowserStore?

    init(delegate: QuotexBrowserStore) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.handleScriptMessageOnMainActor(name: message.name, body: message.body)
    }
}

// MARK: - Sendable Bridge Message Envelope

private enum BridgeInboundMessage: Sendable {
    case hookStatus(installed: Bool, host: String)
    case wsBatch([BridgeFramePayload])
    case domTelemetry(pair: String?, payoutPercent: Int?, expirySeconds: Int?)
    case jsError(source: String, name: String, message: String, stack: String)
}

public struct RedactedDiagnosticFrame: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let timestamp: Date
    public let direction: FrameDirection
    public let summary: String
}

public struct JSAlertPromptState: Identifiable {
    public enum Kind {
        case alert(message: String, completion: @MainActor () -> Void)
        case confirm(message: String, completion: @MainActor (Bool) -> Void)
        case prompt(message: String, defaultText: String, completion: @MainActor (String?) -> Void)
    }
    public let id = UUID()
    public let kind: Kind
}

// MARK: - Root @MainActor Quotex Browser & Telemetry Store

@MainActor
@Observable
public final class QuotexBrowserStore: NSObject {
    public static let mirrorURLs: [(label: String, url: String)] = [
        ("qxbroker.com", "https://qxbroker.com/en/trade"),
        ("quotex.com", "https://quotex.com/en/trade"),
        ("market-qx.pro", "https://market-qx.pro/en/trade")
    ]

    // MARK: - Browser & WebView State
    public private(set) var webView: QXPersistentWebView?
    public var oauthPopupWebView: WKWebView?
    public var isPresentingOAuthPopup: Bool = false
    public var activeJSAlert: JSAlertPromptState?

    public var currentURLString: String = "https://qxbroker.com/en/trade"
    public var canGoBack: Bool = false
    public var canGoForward: Bool = false
    public var isLoadingPage: Bool = false
    public var isTradeTabVisible: Bool = true {
        didSet {
            webView?.allowFocusForTradeTab = isTradeTabVisible
            webView?.isUserInteractionEnabled = isTradeTabVisible
            if !isTradeTabVisible {
                webView?.endEditing(true)
                webView?.resignFirstResponder()
            }
        }
    }

    // MARK: - Recovery & Watchdog State
    public var requiresManualReloadBanner: Bool = false
    public var showZeroTrafficWarning: Bool = false
    public var showLowerTimeframeBanner: Bool = false
    public var proxyHookInstalled: Bool = false
    public var schemaDriftDetected: Bool = false
    public var unknownFrameSkeletons: [String] = []
    public var lastFrameAgeSeconds: Double = .infinity
    public var recentDiagnosticFrames: [RedactedDiagnosticFrame] = []

    // MARK: - Active Pair Priority State Machine
    /// (1) Manual override -> (2) Outgoing ws.send single-pair switch -> (3) DOM MutationObserver
    public var manualPairOverride: CanonicalSymbol?
    public private(set) var wsDetectedPair: CanonicalSymbol?
    public private(set) var domDetectedPair: CanonicalSymbol?
    public private(set) var activeSymbol: CanonicalSymbol = SymbolNormalizer.normalize("EURUSD_otc")
    public private(set) var activeSymbolGenerationID: UInt64 = 1
    public private(set) var quotexExpirySeconds: Int?

    // MARK: - Aggregated Market & Signal HUD State
    public private(set) var aggregator = MTFCandleAggregator()
    public private(set) var payoutResolver = PayoutResolver()
    public private(set) var activeSnapshot: MTFMarketSnapshot?
    public private(set) var activePayoutResolution: PayoutResolution = PayoutResolution(rate: 0.85, isOpen: true, source: .manualEstimate, isEstimated: true)
    public var currentDecisionTrace: SignalDecisionTrace?
    public var preOpenAbortReason: String?
    public var isGeneratingSignal: Bool = false

    // MARK: - Callbacks Wired by App Root
    public var onOrderClosed: ((String, CanonicalSymbol, Decimal, Decimal, Decimal, TradeDirection?, TimeInterval, TimeInterval) -> Void)?
    public var onClosedBarCommitted: ((String, [ClosedBar]) -> Void)?
    public var onActiveSymbolChanged: ((CanonicalSymbol, UInt64) -> Void)?
    public var onLiveTickForPreOpenCheck: ((MTFMarketSnapshot) -> Void)?

    // MARK: - Internal Engine & Async FIFO Plumbing
    private var parser = QuotexStreamParser()
    private var inboundContinuation: AsyncStream<BridgeInboundMessage>.Continuation?
    private var consumerTask: Task<Void, Never>?
    private var closeBoundaryTimerTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var uiThrottleTask: Task<Void, Never>?
    private var activeResearchTask: Task<Void, Never>?

    private var lastFrameMonotonicNs: UInt64 = 0
    private var lastUIEmitMonotonicNs: UInt64 = 0
    private var webContentCrashTimestamps: [UInt64] = []
    private var didLoadInitialURL = false
    private let deferNetworkLoad: Bool
    private let logger: ForensicLogger

    public init(logger: ForensicLogger = .shared, deferNetworkLoad: Bool = false) {
        self.logger = logger
        self.deferNetworkLoad = deferNetworkLoad
        super.init()
        startInboundConsumer()
        startCoalescedBoundaryTimer()
    }

    /// Lazily constructs the persistent `QXPersistentWebView` strictly AFTER `UIApplicationMain`
    /// and `UIWindowScene` are initialized (called from `QXWebViewHostController.viewDidLoad()`),
    /// preventing uninitialized UIKit `UIGestureEnvironment` nil-insertion crashes on first tap.
    public func ensureWebView(initialFrame: CGRect) -> QXPersistentWebView {
        if let existing = webView {
            return existing
        }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        // Safari parity via applicationNameForUserAgent ONLY (leave customUserAgent = nil)
        let osVer = UIDevice.current.systemVersion.split(separator: ".").prefix(2).joined(separator: ".")
        let safeVer = osVer.isEmpty ? "17.0" : osVer
        config.applicationNameForUserAgent = "Version/\(safeVer) Mobile/15E148 Safari/604.1"

        let userScript = WKUserScript(
            source: QuotexBridgeScript.source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        )
        config.userContentController.addUserScript(userScript)

        let safeFrame = (initialFrame.width > 0 && initialFrame.height > 0)
            ? initialFrame
            : CGRect(x: 0, y: 0, width: 390, height: 760)
        let wv = QXPersistentWebView(frame: safeFrame, configuration: config)
        wv.customUserAgent = nil
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        // Disable screen-edge swipe-back gesture (Back/Forward live in Browser Menu) to avoid
        // chart pan interference and iOS 26/27 UIScreenEdgePanGestureRecognizer graph conflicts.
        wv.allowsBackForwardNavigationGestures = false
        wv.isOpaque = true
        wv.backgroundColor = .black
        wv.allowFocusForTradeTab = isTradeTabVisible
        wv.isUserInteractionEnabled = isTradeTabVisible

        let weakProxy = WeakScriptMessageHandler(delegate: self)
        wv.configuration.userContentController.add(weakProxy, contentWorld: .page, name: QuotexBridgeScript.handlerName)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        self.webView = wv

        if !deferNetworkLoad {
            loadInitialURLIfNeeded()
        }
        return wv
    }

    public func teardown() {
        consumerTask?.cancel()
        closeBoundaryTimerTask?.cancel()
        watchdogTask?.cancel()
        uiThrottleTask?.cancel()
        activeResearchTask?.cancel()
        inboundContinuation?.finish()

        webView?.configuration.userContentController.removeScriptMessageHandler(
            forName: QuotexBridgeScript.handlerName,
            contentWorld: .page
        )
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        dismissOAuthPopup()
    }

    // MARK: - Navigation & Mirror Switching

    public func loadInitialURLIfNeeded() {
        guard !didLoadInitialURL, webView != nil else { return }
        didLoadInitialURL = true
        navigate(to: currentURLString)
    }

    public func navigate(to urlString: String) {
        var normalized = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalized.lowercased().hasPrefix("http://") && !normalized.lowercased().hasPrefix("https://") {
            normalized = "https://" + normalized
        }
        guard let url = URL(string: normalized) else { return }
        currentURLString = normalized
        requiresManualReloadBanner = false
        webView?.load(URLRequest(url: url))
    }

    public func reloadChart() {
        requiresManualReloadBanner = false
        parser.resetAll()
        aggregator.beginResyncOnWakeOrReconnect()
        webView?.reload()
    }

    public func goBack() {
        if webView?.canGoBack == true { webView?.goBack() }
    }

    public func goForward() {
        if webView?.canGoForward == true { webView?.goForward() }
    }

    public func setManualPairOverride(_ symbol: CanonicalSymbol?) {
        manualPairOverride = symbol
        recomputeActiveSymbol()
    }

    public func pinSymbolsForJournal(_ openSymbolIds: Set<String>) {
        var pinned = openSymbolIds
        pinned.insert(activeSymbol.id)
        aggregator.setPinnedSymbols(pinned)
    }

    // MARK: - Scene Phase Lifecycle & Watchdog

    public func handleScenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            logger.updateFOOMSentinel(lifecycleState: "active")
            aggregator.beginResyncOnWakeOrReconnect()
            startActiveRouteWatchdog()
        case .inactive:
            logger.updateFOOMSentinel(lifecycleState: "inactive")
        case .background:
            nudgeCookiePersistence()
            logger.flushForBackgroundEntry()
            watchdogTask?.cancel()
        @unknown default:
            break
        }
    }

    public func nudgeCookiePersistence() {
        webView?.configuration.websiteDataStore.httpCookieStore.getAllCookies { _ in }
    }

    public var isOnConfirmedTradingRoute: Bool {
        guard !isPresentingOAuthPopup else { return false }
        let lower = currentURLString.lowercased()
        if lower.contains("/sign-in") || lower.contains("/login") || lower.contains("/sign-up") || lower.contains("challenge") {
            return false
        }
        return lower.contains("/trade") || lower.contains("/demo-trade")
    }

    private func startActiveRouteWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000) // 8s wake watchdog
            guard !Task.isCancelled, let self else { return }
            self.evaluateZeroTrafficStatus()
        }
    }

    private func evaluateZeroTrafficStatus() {
        guard isOnConfirmedTradingRoute else {
            showZeroTrafficWarning = false
            return
        }
        let nowNs = MonotonicClock.nowNanoseconds()
        let age = lastFrameMonotonicNs > 0
            ? MonotonicClock.secondsBetween(startNs: lastFrameMonotonicNs, endNs: nowNs)
            : .infinity
        lastFrameAgeSeconds = age
        showZeroTrafficWarning = age > 10.0
    }

    // MARK: - Synchronous @MainActor Script Message Extraction -> Bounded FIFO AsyncStream

    fileprivate func handleScriptMessageOnMainActor(name: String, body: Any) {
        guard name == QuotexBridgeScript.handlerName, let dict = body as? [String: Any],
              let kind = dict["kind"] as? String else {
            return
        }
        let nowNs = MonotonicClock.nowNanoseconds()
        let wallNow = Date()

        switch kind {
        case "hookStatus":
            let installed = (dict["installed"] as? Bool) ?? false
            let host = (dict["host"] as? String) ?? ""
            inboundContinuation?.yield(.hookStatus(installed: installed, host: host))

        case "wsBatch":
            guard let rawFrames = dict["frames"] as? [[String: Any]] else { return }
            var payloads: [BridgeFramePayload] = []
            payloads.reserveCapacity(rawFrames.count)
            for item in rawFrames {
                let socketId = (item["socketId"] as? Int) ?? 0
                let seq = (item["seq"] as? Int) ?? 0
                let dirStr = (item["direction"] as? String) ?? "IN"
                let dir = FrameDirection(rawValue: dirStr) ?? .incoming
                let isBin = (item["isBinary"] as? Bool) ?? false
                let txt = item["text"] as? String
                let b64 = item["base64"] as? String
                payloads.append(BridgeFramePayload(
                    socketId: socketId,
                    seq: seq,
                    direction: dir,
                    isBinary: isBin,
                    text: txt,
                    base64Payload: b64,
                    receivedAtMonotonicNs: nowNs,
                    receivedAtWall: wallNow
                ))
            }
            if !payloads.isEmpty {
                inboundContinuation?.yield(.wsBatch(payloads))
            }

        case "domTelemetry":
            let pair = dict["pair"] as? String
            let payout = dict["payoutPercent"] as? Int
            let expiry = dict["expirySeconds"] as? Int
            inboundContinuation?.yield(.domTelemetry(pair: pair, payoutPercent: payout, expirySeconds: expiry))

        case "jsError":
            let src = (dict["source"] as? String) ?? "js"
            let errName = (dict["name"] as? String) ?? "Error"
            let msg = (dict["message"] as? String) ?? ""
            let stack = (dict["stack"] as? String) ?? ""
            inboundContinuation?.yield(.jsError(source: src, name: errName, message: msg, stack: stack))

        default:
            break
        }
    }

    private func startInboundConsumer() {
        let (stream, continuation) = AsyncStream<BridgeInboundMessage>.makeStream(bufferingPolicy: .bufferingOldest(256))
        self.inboundContinuation = continuation

        consumerTask = Task { [weak self] in
            for await msg in stream {
                guard !Task.isCancelled, let self else { break }
                self.processInboundMessage(msg)
            }
        }
    }

    private func processInboundMessage(_ message: BridgeInboundMessage) {
        switch message {
        case .hookStatus(let installed, let host):
            proxyHookInstalled = installed
            logger.updateTelemetryContext { ctx in
                ctx.proxyHookInstalled = installed
                ctx.activeURLHost = host
            }
            logger.log(level: .info, subsystem: "Bridge", message: "WebSocket proxy hook status: \(installed ? "YES" : "NO") on \(host)")

        case .jsError(let source, let name, let msg, let stack):
            logger.logAuto(
                level: .warn,
                subsystem: "WebJS",
                "\(source) \(name): \(msg)",
                metadata: ["stack": stack]
            )

        case .domTelemetry(let pairRaw, let payoutPct, let expirySec):
            if let expirySec, expirySec >= 60 {
                quotexExpirySeconds = expirySec
            }
            if let pairRaw, !pairRaw.isEmpty {
                let normalized = SymbolNormalizer.normalize(pairRaw)
                if !normalized.baseCode.isEmpty {
                    domDetectedPair = normalized
                    recomputeActiveSymbol()
                }
            }
            if let payoutPct {
                let rate = Double(max(0, min(100, payoutPct))) / 100.0
                let quote = PayoutQuote(
                    canonicalSymbolId: activeSymbol.id,
                    expirySeconds: quotexExpirySeconds ?? 0,
                    rate: rate,
                    isOpen: payoutPct > 0,
                    source: .dom,
                    updatedAtMonotonicNs: MonotonicClock.nowNanoseconds(),
                    updatedAtWall: Date()
                )
                payoutResolver.update(quote)
            }

        case .wsBatch(let frames):
            let nowNs = MonotonicClock.nowNanoseconds()
            lastFrameMonotonicNs = nowNs
            showZeroTrafficWarning = false
            aggregator.recordSocketActivity(monotonicNowNs: nowNs)

            for frame in frames {
                appendDiagnosticFrame(frame)
                let events = parser.parse(frame)
                for event in events {
                    handleParsedEvent(event, monotonicNowNs: frame.receivedAtMonotonicNs)
                }
            }

            schemaDriftDetected = parser.schemaDriftDetected
            unknownFrameSkeletons = parser.lastUnknownSkeletons
            emitThrottledUISnapshot(monotonicNowNs: nowNs)
        }
    }

    private func handleParsedEvent(_ event: ParsedQuotexEvent, monotonicNowNs: UInt64) {
        switch event {
        case .tick(let symbol, let priceDec, let priceDbl, let serverTs, let vol):
            let closedBars = aggregator.ingestLiveTick(
                symbol: symbol,
                priceDecimal: priceDec,
                priceDouble: priceDbl,
                serverTimestamp: serverTs,
                volume: vol,
                monotonicNowNs: monotonicNowNs
            )
            if !closedBars.isEmpty {
                onClosedBarCommitted?(symbol.id, closedBars)
            }
            if symbol.id == activeSymbol.id, let snap = aggregator.snapshot(for: symbol.id, monotonicNowNs: monotonicNowNs) {
                onLiveTickForPreOpenCheck?(snap)
            }

        case .historyBackfill(let symbol, let periodSeconds, let bars):
            aggregator.ingestHistoricalBackfill(
                symbol: symbol,
                bars: bars,
                periodSeconds: periodSeconds,
                monotonicNowNs: monotonicNowNs
            )
            if symbol.id == activeSymbol.id {
                showLowerTimeframeBanner = periodSeconds > 60
                if let snap = aggregator.snapshot(for: symbol.id, monotonicNowNs: monotonicNowNs) {
                    activeSnapshot = snap
                }
            }
            if let snap = aggregator.snapshot(for: symbol.id, monotonicNowNs: monotonicNowNs), !snap.bars1M.isEmpty {
                onClosedBarCommitted?(symbol.id, snap.bars1M)
            }

        case .payoutUpdate(let symbol, let expirySec, let rate, let isOpen):
            payoutResolver.update(PayoutQuote(
                canonicalSymbolId: symbol.id,
                expirySeconds: expirySec,
                rate: rate,
                isOpen: isOpen,
                source: .webSocket,
                updatedAtMonotonicNs: monotonicNowNs,
                updatedAtWall: Date()
            ))

        case .activePairSwitch(let symbol):
            wsDetectedPair = symbol
            recomputeActiveSymbol()

        case .orderClosed(let orderId, let symbol, let openDec, let closeDec, let profitDec, let dir, let openTime, let closeTime):
            onOrderClosed?(orderId, symbol, openDec, closeDec, profitDec, dir, openTime, closeTime)

        case .socketReset:
            aggregator.beginResyncOnWakeOrReconnect()

        case .unknownFrame:
            break
        }
    }

    private func recomputeActiveSymbol() {
        let nextSymbol = manualPairOverride ?? wsDetectedPair ?? domDetectedPair ?? activeSymbol
        guard nextSymbol.id != activeSymbol.id else { return }

        activeSymbol = nextSymbol
        activeSymbolGenerationID &+= 1
        activeResearchTask?.cancel()
        payoutResolver.clearDOMPayouts()
        currentDecisionTrace = nil
        preOpenAbortReason = nil
        showLowerTimeframeBanner = false
        aggregator.pin(symbolId: nextSymbol.id)
        activeSnapshot = aggregator.snapshot(for: nextSymbol.id, monotonicNowNs: MonotonicClock.nowNanoseconds())

        logger.updateTelemetryContext { ctx in
            ctx.activeSymbolId = nextSymbol.id
            ctx.activeMode = nextSymbol.mode.rawValue
        }
        logger.log(level: .info, subsystem: "PairState", message: "Switched active pair -> \(nextSymbol.id) (gen \(activeSymbolGenerationID))")
        onActiveSymbolChanged?(nextSymbol, activeSymbolGenerationID)
    }

    private func emitThrottledUISnapshot(monotonicNowNs: UInt64) {
        let evalSec = Int(floor(aggregator.clockSync.peekEvalServerTime(at: monotonicNowNs))) % 60
        // 2-4 Hz normal (250ms), up to 8 Hz during :50-:59 (125ms)
        let minIntervalNs: UInt64 = (evalSec >= 50) ? 125_000_000 : 250_000_000
        guard monotonicNowNs >= lastUIEmitMonotonicNs + minIntervalNs else { return }
        lastUIEmitMonotonicNs = monotonicNowNs

        activeSnapshot = aggregator.snapshot(for: activeSymbol.id, monotonicNowNs: monotonicNowNs)
        let targetExpiry = quotexExpirySeconds ?? currentDecisionTrace?.recommendedExpirySeconds ?? 60
        activePayoutResolution = payoutResolver.resolve(
            symbolId: activeSymbol.id,
            expirySeconds: targetExpiry,
            monotonicNowNs: monotonicNowNs
        )
        lastFrameAgeSeconds = lastFrameMonotonicNs > 0
            ? MonotonicClock.secondsBetween(startNs: lastFrameMonotonicNs, endNs: monotonicNowNs)
            : .infinity
    }

    private func startCoalescedBoundaryTimer() {
        closeBoundaryTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { break }
                let nowNs = MonotonicClock.nowNanoseconds()
                let committed = self.aggregator.flushClosedBoundaries(monotonicNowNs: nowNs)
                for (symId, bars) in committed {
                    self.onClosedBarCommitted?(symId, bars)
                }
                self.evaluateZeroTrafficStatus()
                self.emitThrottledUISnapshot(monotonicNowNs: nowNs)
            }
        }
    }

    private func appendDiagnosticFrame(_ frame: BridgeFramePayload) {
        let rawPreview: String
        if let txt = frame.text, !txt.isEmpty {
            rawPreview = txt
        } else if let b64 = frame.base64Payload {
            rawPreview = "bin(\(b64.count) b64 chars)"
        } else {
            rawPreview = "(empty)"
        }
        let redacted = LogRedactor.redact(rawPreview, maxLength: 180)
        logger.recordRedactedWSPreview("[\(frame.direction.rawValue) s\(frame.socketId)#\(frame.seq)] \(redacted)")
        recentDiagnosticFrames.append(RedactedDiagnosticFrame(
            timestamp: frame.receivedAtWall,
            direction: frame.direction,
            summary: "[s\(frame.socketId)#\(frame.seq)] \(redacted)"
        ))
        if recentDiagnosticFrames.count > 25 {
            recentDiagnosticFrames.removeFirst(recentDiagnosticFrames.count - 25)
        }
    }

    public func dismissOAuthPopup() {
        if let popup = oauthPopupWebView {
            popup.navigationDelegate = nil
            popup.uiDelegate = nil
            popup.stopLoading()
        }
        oauthPopupWebView = nil
        isPresentingOAuthPopup = false
        nudgeCookiePersistence()
    }
}

// MARK: - WKNavigationDelegate & WKUIDelegate (iOS 17+ @MainActor-Isolated)

extension QuotexBrowserStore: WKNavigationDelegate, WKUIDelegate {

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let scheme = (url.scheme ?? "").lowercased()
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true

        if scheme == "http" || scheme == "https" || url.absoluteString.lowercased() == "about:blank" {
            decisionHandler(.allow)
            return
        }
        if !isMainFrame && (scheme == "blob" || scheme == "data" || scheme == "about") {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoadingPage = true
        if let urlStr = webView.url?.absoluteString {
            currentURLString = urlStr
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        isLoadingPage = false
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let urlStr = webView.url?.absoluteString {
            currentURLString = urlStr
            if isOnConfirmedTradingRoute {
                nudgeCookiePersistence()
                startActiveRouteWatchdog()
            }
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        isLoadingPage = false
        let nsErr = error as NSError
        if nsErr.code != NSURLErrorCancelled {
            logger.logAuto(
                level: .error,
                subsystem: "WebKit",
                "Navigation failed: \(nsErr.localizedDescription)",
                errorDomain: nsErr.domain,
                errorCode: nsErr.code
            )
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else {
            dismissOAuthPopup()
            return
        }
        let nowNs = MonotonicClock.nowNanoseconds()
        logger.log(level: .critical, subsystem: "WebKit", message: "WKWebView WebContent process terminated; resetting parser & socket state")
        parser.resetAll()
        aggregator.beginResyncOnWakeOrReconnect()

        // Bounded recovery: max 3 auto-reloads per 60s, then manual "Reload Chart" banner
        let cutoff = nowNs > 60_000_000_000 ? (nowNs - 60_000_000_000) : 0
        webContentCrashTimestamps.removeAll { $0 < cutoff }
        webContentCrashTimestamps.append(nowNs)

        if webContentCrashTimestamps.count <= 3 {
            webView.reload()
        } else {
            requiresManualReloadBanner = true
        }
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Initialize modal child WKWebView with the EXACT configuration WebKit passes
        let initialFrame: CGRect
        if let hostBounds = self.webView?.bounds, hostBounds.width > 0, hostBounds.height > 0 {
            initialFrame = hostBounds
        } else {
            initialFrame = CGRect(x: 0, y: 0, width: 390, height: 760)
        }
        let child = WKWebView(frame: initialFrame, configuration: configuration)
        child.navigationDelegate = self
        child.uiDelegate = self
        child.customUserAgent = nil
        oauthPopupWebView = child
        isPresentingOAuthPopup = true
        return child
    }

    public func webViewDidClose(_ webView: WKWebView) {
        if webView === oauthPopupWebView {
            dismissOAuthPopup()
        }
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        activeJSAlert = JSAlertPromptState(kind: .alert(message: message, completion: completionHandler))
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        activeJSAlert = JSAlertPromptState(kind: .confirm(message: message, completion: completionHandler))
    }

    public func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (String?) -> Void
    ) {
        activeJSAlert = JSAlertPromptState(kind: .prompt(message: prompt, defaultText: defaultText ?? "", completion: completionHandler))
    }
}
