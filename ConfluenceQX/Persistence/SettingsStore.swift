import Foundation
import Observation
import QXSignalEngine

public enum StrategyPoolKind: String, CaseIterable, Identifiable, Sendable {
    case otc = "OTC"
    case liveCrypto = "Live Crypto"
    case liveForex = "Live Forex / Metals / Indices"

    public var id: String { rawValue }
}

public struct PoolGuardrailStatus: Sendable, Equatable {
    public let pool: StrategyPoolKind
    public let enabledCount: Int
    public let maxCount: Int
    public let currentMinAlignment: Int

    public var isPoolDisabled: Bool { enabledCount == 0 }
    public var isThresholdUnreachable: Bool { enabledCount > 0 && currentMinAlignment > enabledCount }
    public var needsAttention: Bool { isPoolDisabled || isThresholdUnreachable }

    public var warningMessage: String? {
        if isPoolDisabled {
            return "\(pool.rawValue) has 0 enabled strategies — signals disabled."
        }
        if isThresholdUnreachable {
            return "\(pool.rawValue) Min Alignment (\(currentMinAlignment)+) exceeds enabled strategies (\(enabledCount))."
        }
        return nil
    }

    public var fixButtonTitle: String {
        isPoolDisabled ? "Pool Disabled — Restore Defaults" : "Clamp to \(enabledCount)+"
    }
}

@MainActor
@Observable
public final class SettingsStore {
    private static let keyPrefix = "qx.v1."

    private let defaults: UserDefaults
    public var onConfigChanged: ((EngineConfigSnapshot) -> Void)?

    // MARK: - Engine Config Properties (All UserDefaults keys prefixed "qx.v1.")

    public var otcMinAlignment: Int { didSet { persistAndNotify() } }
    public var liveCryptoMinAlignment: Int { didSet { persistAndNotify() } }
    public var liveForexMinAlignment: Int { didSet { persistAndNotify() } }
    public var minPayoutPercent: Int { didSet { persistAndNotify() } }
    public var minConfidencePercent: Int { didSet { persistAndNotify() } }
    public var minEVFloor: Double { didSet { persistAndNotify() } }
    public var newsWindowMinutes: Int { didSet { persistAndNotify() } }
    public var newsKillSwitchMode: NewsKillSwitchMode { didSet { persistAndNotify() } }
    public var failClosedCalendar: Bool { didSet { persistAndNotify() } }
    public var expiryOption: ExpiryOption { didSet { persistAndNotify() } }
    public var mtfLockEnabled: Bool { didSet { persistAndNotify() } }
    public var rsiPeriod: RSIPeriodOption { didSet { persistAndNotify() } }
    public var enabledLiveStrategies: Set<LiveStrategyID> { didSet { persistAndNotify() } }
    public var enabledOTCStrategies: Set<OTCStrategyID> { didSet { persistAndNotify() } }
    public var enabledGates: Set<BehavioralGateID> { didSet { persistAndNotify() } }
    public var manualPayoutPercent: Int { didSet { persistAndNotify() } }
    public var customRSSFeeds: [String] { didSet { persistAndNotify() } }

    // MARK: - UX / Ergonomics Preferences

    public var hapticsEnabled: Bool { didSet { defaults.set(hapticsEnabled, forKey: Self.key("hapticsEnabled")) } }
    public var usePureBlackAMOLED: Bool { didSet { defaults.set(usePureBlackAMOLED, forKey: Self.key("usePureBlackAMOLED")) } }
    public var useColorBlindSafe: Bool { didSet { defaults.set(useColorBlindSafe, forKey: Self.key("useColorBlindSafe")) } }
    public var verboseForensicTrace: Bool {
        didSet {
            defaults.set(verboseForensicTrace, forKey: Self.key("verboseForensicTrace"))
            ForensicLogger.shared.verboseTraceEnabled = verboseForensicTrace
        }
    }

    private var isBootstrapping = true

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let def = EngineConfigSnapshot.default

        if let data = defaults.data(forKey: Self.key("engineConfigSnapshot")),
           let decoded = try? JSONDecoder().decode(EngineConfigSnapshot.self, from: data) {
            self.otcMinAlignment = decoded.otcMinAlignment
            self.liveCryptoMinAlignment = decoded.liveCryptoMinAlignment
            self.liveForexMinAlignment = decoded.liveForexMinAlignment
            self.minPayoutPercent = decoded.minPayoutPercent
            self.minConfidencePercent = decoded.minConfidencePercent
            self.minEVFloor = decoded.minEVFloor
            self.newsWindowMinutes = decoded.newsWindowMinutes
            self.newsKillSwitchMode = decoded.newsKillSwitchMode
            self.failClosedCalendar = decoded.failClosedCalendar
            self.expiryOption = decoded.expiryOption
            self.mtfLockEnabled = decoded.mtfLockEnabled
            self.rsiPeriod = decoded.rsiPeriod
            self.enabledLiveStrategies = decoded.enabledLiveStrategies
            self.enabledOTCStrategies = decoded.enabledOTCStrategies
            self.enabledGates = decoded.enabledGates
            self.manualPayoutPercent = decoded.manualPayoutPercent
            self.customRSSFeeds = decoded.customRSSFeeds
        } else {
            self.otcMinAlignment = def.otcMinAlignment
            self.liveCryptoMinAlignment = def.liveCryptoMinAlignment
            self.liveForexMinAlignment = def.liveForexMinAlignment
            self.minPayoutPercent = def.minPayoutPercent
            self.minConfidencePercent = def.minConfidencePercent
            self.minEVFloor = def.minEVFloor
            self.newsWindowMinutes = def.newsWindowMinutes
            self.newsKillSwitchMode = def.newsKillSwitchMode
            self.failClosedCalendar = def.failClosedCalendar
            self.expiryOption = def.expiryOption
            self.mtfLockEnabled = def.mtfLockEnabled
            self.rsiPeriod = def.rsiPeriod
            self.enabledLiveStrategies = def.enabledLiveStrategies
            self.enabledOTCStrategies = def.enabledOTCStrategies
            self.enabledGates = def.enabledGates
            self.manualPayoutPercent = def.manualPayoutPercent
            self.customRSSFeeds = def.customRSSFeeds
        }

        self.hapticsEnabled = defaults.object(forKey: Self.key("hapticsEnabled")) as? Bool ?? true
        self.usePureBlackAMOLED = defaults.object(forKey: Self.key("usePureBlackAMOLED")) as? Bool ?? false
        self.useColorBlindSafe = defaults.object(forKey: Self.key("useColorBlindSafe")) as? Bool ?? false
        self.verboseForensicTrace = defaults.object(forKey: Self.key("verboseForensicTrace")) as? Bool ?? false
        ForensicLogger.shared.verboseTraceEnabled = self.verboseForensicTrace

        self.isBootstrapping = false
        let initialHash = snapshot.configSnapshotHash
        ForensicLogger.shared.updateTelemetryContext { ctx in
            ctx.configSnapshotHash = initialHash
        }
    }

    public var snapshot: EngineConfigSnapshot {
        EngineConfigSnapshot(
            otcMinAlignment: otcMinAlignment,
            liveCryptoMinAlignment: liveCryptoMinAlignment,
            liveForexMinAlignment: liveForexMinAlignment,
            minPayoutPercent: minPayoutPercent,
            minConfidencePercent: minConfidencePercent,
            minEVFloor: minEVFloor,
            newsWindowMinutes: newsWindowMinutes,
            newsKillSwitchMode: newsKillSwitchMode,
            failClosedCalendar: failClosedCalendar,
            expiryOption: expiryOption,
            mtfLockEnabled: mtfLockEnabled,
            rsiPeriod: rsiPeriod,
            enabledLiveStrategies: enabledLiveStrategies,
            enabledOTCStrategies: enabledOTCStrategies,
            enabledGates: enabledGates,
            manualPayoutPercent: manualPayoutPercent,
            customRSSFeeds: customRSSFeeds
        )
    }

    public var configSnapshotHash: String {
        snapshot.configSnapshotHash
    }

    // MARK: - Toggle Helpers

    public func isLiveStrategyEnabled(_ id: LiveStrategyID) -> Bool {
        enabledLiveStrategies.contains(id)
    }

    public func setLiveStrategy(_ id: LiveStrategyID, enabled: Bool) {
        if enabled { enabledLiveStrategies.insert(id) } else { enabledLiveStrategies.remove(id) }
    }

    public func isOTCStrategyEnabled(_ id: OTCStrategyID) -> Bool {
        enabledOTCStrategies.contains(id)
    }

    public func setOTCStrategy(_ id: OTCStrategyID, enabled: Bool) {
        if enabled { enabledOTCStrategies.insert(id) } else { enabledOTCStrategies.remove(id) }
    }

    public func isGateEnabled(_ id: BehavioralGateID) -> Bool {
        if id == .mtfAlignmentLock { return mtfLockEnabled }
        return enabledGates.contains(id)
    }

    public func setGate(_ id: BehavioralGateID, enabled: Bool) {
        if id == .mtfAlignmentLock {
            mtfLockEnabled = enabled
            if enabled { enabledGates.insert(.mtfAlignmentLock) } else { enabledGates.remove(.mtfAlignmentLock) }
            return
        }
        if enabled { enabledGates.insert(id) } else { enabledGates.remove(id) }
    }

    // MARK: - Per-Pool Settings Alignment Guardrails (OTC 6, Live Crypto 5, Live Forex 4)

    public func guardrailStatus(for pool: StrategyPoolKind) -> PoolGuardrailStatus {
        switch pool {
        case .otc:
            return PoolGuardrailStatus(
                pool: .otc,
                enabledCount: enabledOTCStrategies.count,
                maxCount: OTCStrategyID.allCases.count, // 6
                currentMinAlignment: otcMinAlignment
            )
        case .liveCrypto:
            return PoolGuardrailStatus(
                pool: .liveCrypto,
                enabledCount: enabledLiveStrategies.count,
                maxCount: LiveStrategyID.allCases.count, // 5
                currentMinAlignment: liveCryptoMinAlignment
            )
        case .liveForex:
            let nonSpotEnabled = enabledLiveStrategies.filter { $0 != .crossVenueSpotLag }.count
            return PoolGuardrailStatus(
                pool: .liveForex,
                enabledCount: nonSpotEnabled,
                maxCount: LiveStrategyID.allCases.count - 1, // 4
                currentMinAlignment: liveForexMinAlignment
            )
        }
    }

    public func applyGuardrailFix(for pool: StrategyPoolKind) {
        let status = guardrailStatus(for: pool)
        switch pool {
        case .otc:
            if status.isPoolDisabled {
                enabledOTCStrategies = Set(OTCStrategyID.allCases)
                otcMinAlignment = 2
            } else {
                otcMinAlignment = max(1, min(otcMinAlignment, status.enabledCount))
            }
        case .liveCrypto:
            if status.isPoolDisabled {
                enabledLiveStrategies = Set(LiveStrategyID.allCases)
                liveCryptoMinAlignment = 2
            } else {
                liveCryptoMinAlignment = max(1, min(liveCryptoMinAlignment, status.enabledCount))
            }
        case .liveForex:
            if status.isPoolDisabled {
                let forexDefaults = LiveStrategyID.allCases.filter { $0 != .crossVenueSpotLag }
                enabledLiveStrategies.formUnion(forexDefaults)
                liveForexMinAlignment = 2
            } else {
                liveForexMinAlignment = max(1, min(liveForexMinAlignment, status.enabledCount))
            }
        }
    }

    public func resetToDefaults() {
        let def = EngineConfigSnapshot.default
        isBootstrapping = true
        otcMinAlignment = def.otcMinAlignment
        liveCryptoMinAlignment = def.liveCryptoMinAlignment
        liveForexMinAlignment = def.liveForexMinAlignment
        minPayoutPercent = def.minPayoutPercent
        minConfidencePercent = def.minConfidencePercent
        minEVFloor = def.minEVFloor
        newsWindowMinutes = def.newsWindowMinutes
        newsKillSwitchMode = def.newsKillSwitchMode
        failClosedCalendar = def.failClosedCalendar
        expiryOption = def.expiryOption
        mtfLockEnabled = def.mtfLockEnabled
        rsiPeriod = def.rsiPeriod
        enabledLiveStrategies = def.enabledLiveStrategies
        enabledOTCStrategies = def.enabledOTCStrategies
        enabledGates = def.enabledGates
        manualPayoutPercent = def.manualPayoutPercent
        customRSSFeeds = def.customRSSFeeds
        isBootstrapping = false
        persistAndNotify()
    }

    private func persistAndNotify() {
        guard !isBootstrapping else { return }
        let snap = snapshot
        if let data = try? JSONEncoder().encode(snap) {
            defaults.set(data, forKey: Self.key("engineConfigSnapshot"))
        }
        ForensicLogger.shared.updateTelemetryContext { ctx in
            ctx.configSnapshotHash = snap.configSnapshotHash
        }
        onConfigChanged?(snap)
    }

    private static func key(_ name: String) -> String {
        keyPrefix + name
    }
}
