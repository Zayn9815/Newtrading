import Foundation
import os
import os.log
import SwiftUI
import UniformTypeIdentifiers
import UIKit
import QXSignalEngine
import QXCrashSignal

// MARK: - Forensic Log Models

public struct ForensicLogRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let monotonicNs: UInt64
    public let isMainThread: Bool
    public let level: ForensicLogLevel
    public let subsystem: String
    public let message: String
    public let metadata: [String: String]
    public let fileID: String
    public let function: String
    public let line: Int
    public let errorDomain: String?
    public let errorCode: Int?
    public let fingerprint: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        monotonicNs: UInt64 = MonotonicClock.nowNanoseconds(),
        isMainThread: Bool = pthread_main_np() != 0,
        level: ForensicLogLevel,
        subsystem: String,
        message: String,
        metadata: [String: String] = [:],
        fileID: String,
        function: String,
        line: Int,
        errorDomain: String? = nil,
        errorCode: Int? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.monotonicNs = monotonicNs
        self.isMainThread = isMainThread
        self.level = level
        self.subsystem = subsystem
        self.message = message
        self.metadata = metadata
        self.fileID = fileID
        self.function = function
        self.line = line
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        if level >= .error {
            self.fingerprint = "\(subsystem):\(fileID):\(function):\(errorDomain ?? "none"):\(errorCode ?? 0)"
        } else {
            self.fingerprint = nil
        }
    }
}

public struct ErrorGroupSummary: Sendable, Equatable, Identifiable {
    public var id: String { fingerprint }
    public let fingerprint: String
    public let subsystem: String
    public let sampleMessage: String
    public let count: Int
    public let lastSeen: Date
    public let lastLine: Int
}

public struct ForensicTelemetryContext: Codable, Sendable, Equatable {
    public var activeSymbolId: String = "NONE"
    public var activeMode: String = "LIVE"
    public var activeURLHost: String = "none"
    public var configSnapshotHash: String = ""
    public var proxyHookInstalled: Bool = false
    public var latestSignalSummary: String = "None"
}

public struct FOOMSentinelRecord: Codable, Sendable, Equatable {
    public let appVersion: String
    public let buildNumber: String
    public let osVersion: String
    public let bootSessionUUID: String
    public let lifecycleState: String // "active", "inactive", "background", "clean_exit"
    public let physFootprintBytes: UInt64
    public let availableMemoryBytes: UInt64
    public let highMemoryPressure: Bool
    public let debuggerAttached: Bool
    public let updatedAt: Date
}

public struct PreviousCrashNotice: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: String // "POSIX_SIGNAL", "NS_EXCEPTION", "FOOM_SUSPECTED", "UNCLEAN_EXIT"
    public let severity: ForensicLogLevel
    public let summary: String
    public let fileName: String?
    public let detectedAt: Date
}

public struct BinaryImageIdentity: Codable, Sendable, Equatable {
    public let uuid: String
    public let slide: Int64
    public let baseAddressHex: String
}

// MARK: - NSException Trampoline (Pure-Swift C-Function Pointer Safe)

private final class ExceptionBridgeBox: @unchecked Sendable {
    let lock = OSAllocatedUnfairLock<((@Sendable (NSException) -> Void)?)>(initialState: nil)
}

private let gExceptionBridgeBox = ExceptionBridgeBox()
private nonisolated(unsafe) var gPreviousExceptionHandler: (@convention(c) (NSException) -> Void)?

private func qxUncaughtExceptionTrampoline(_ exception: NSException) {
    let handler = gExceptionBridgeBox.lock.withLockIfAvailable { $0 } ?? nil
    handler?(exception)
    gPreviousExceptionHandler?(exception)
}

// MARK: - ForensicLogger (Thread-Safe, Lock-Protected, Serial Utility Drain)

public final class ForensicLogger: ForensicLogSink, @unchecked Sendable {
    public static let shared = ForensicLogger()

    public static let maxFileBytes: Int = 2 * 1024 * 1024 // 2 MB per rolling file
    public static let maxRollingFiles: Int = 5            // 5 x 2 MB = 10 MB
    public static let maxCombinedDirBytes: Int = 15 * 1024 * 1024 // 15 MB combined cap
    public static let maxCrashFiles: Int = 10
    public static let maxDigestBytes: Int = 150 * 1024 // <= 150 KB UTF-8

    private struct LockedState: Sendable {
        var verboseTraceEnabled: Bool = false
        var breadcrumbs: [ForensicLogRecord] = []
        var pendingWriteQueue: [ForensicLogRecord] = []
        var telemetryContext = ForensicTelemetryContext()
        var recentRedactedWSFrames: [String] = []
        var latestDecisionTraceJSON: String?
        var errorCountsByFingerprint: [String: ErrorGroupSummary] = [:]
        var previousCrashNotices: [PreviousCrashNotice] = []
        var totalLogged24h: Int = 0
        var errorCount24h: Int = 0
        var warnCount24h: Int = 0
        var flushTimerScheduled: Bool = false
    }

    public let logsDirectoryURL: URL
    public let metricKitDirectoryURL: URL
    public let exportsDirectoryURL: URL

    private let stateLock: OSAllocatedUnfairLock<LockedState>
    private let ioQueue: DispatchQueue
    private let osLogger: os.Logger
    private let sentinelURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        baseDirectoryURL: URL? = nil,
        installCrashHandlers: Bool = false,
        subsystemName: String = Bundle.main.bundleIdentifier ?? "com.zayn9815.confluenceqx"
    ) {
        let fm = FileManager.default
        let appSupport: URL
        if let custom = baseDirectoryURL {
            appSupport = custom
        } else {
            appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.temporaryDirectory
        }

        let logsDir = appSupport.appendingPathComponent("ForensicLogs", isDirectory: true)
        let metricsDir = appSupport.appendingPathComponent("MetricKit", isDirectory: true)
        let exportsDir = fm.temporaryDirectory.appendingPathComponent("ForensicExports", isDirectory: true)

        self.logsDirectoryURL = logsDir
        self.metricKitDirectoryURL = metricsDir
        self.exportsDirectoryURL = exportsDir
        self.sentinelURL = logsDir.appendingPathComponent("foom_sentinel.json")
        self.stateLock = OSAllocatedUnfairLock(initialState: LockedState())
        self.ioQueue = DispatchQueue(label: "\(subsystemName).forensic.io", qos: .utility)
        self.osLogger = os.Logger(subsystem: subsystemName, category: "Forensic")

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        Self.prepareProtectedDirectory(logsDir)
        Self.prepareProtectedDirectory(metricsDir)
        // Clean stale tmp/ForensicExports on launch
        try? fm.removeItem(at: exportsDir)
        try? fm.createDirectory(at: exportsDir, withIntermediateDirectories: true)

        pruneOldCrashFiles()
        inspectPreviousSessionArtifacts()

        if installCrashHandlers {
            installNativeCrashAndExceptionHandlers()
        }
    }

    // MARK: - Directory Setup (Class C + Excluded From Backup)

    public static func prepareProtectedDirectory(_ url: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ])
        var mutableURL = url
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)
    }

    // MARK: - Crash & Exception Installation

    public func installNativeCrashAndExceptionHandlers() {
        let path = logsDirectoryURL.path
        _ = path.withCString { cPath in
            qx_crash_install(cPath)
        }

        gExceptionBridgeBox.lock.withLock { slot in
            slot = { [weak self] exception in
                self?.persistUncaughtNSException(exception)
            }
        }
        gPreviousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler(qxUncaughtExceptionTrampoline)
    }

    public func binaryImageIdentity() -> BinaryImageIdentity {
        var uuidBuf = [CChar](repeating: 0, count: 64)
        var slide: Int64 = 0
        var baseAddr: UInt64 = 0
        qx_crash_get_binary_image_info(&uuidBuf, uuidBuf.count, &slide, &baseAddr)
        let uuidStr = String(cString: uuidBuf)
        return BinaryImageIdentity(
            uuid: uuidStr.isEmpty ? "UNKNOWN" : uuidStr,
            slide: slide,
            baseAddressHex: String(format: "0x%016llx", baseAddr)
        )
    }

    private func persistUncaughtNSException(_ exception: NSException) {
        // Read last 30 breadcrumbs via try-lock to guarantee zero deadlock in crashing context
        let recentBreadcrumbs: [String] = stateLock.withLockIfAvailable { state in
            state.breadcrumbs.suffix(30).map { rec in
                "[\(rec.level.rawValue)] [\(rec.subsystem)] \(rec.message)"
            }
        } ?? []

        let img = binaryImageIdentity()
        let hexAddresses = exception.callStackReturnAddresses.map { addr in
            String(format: "0x%016llx", addr.uint64Value)
        }

        let payload: [String: Any] = [
            "format": "qx_crash_exception_v1",
            "timestamp": ISO8601DateFormatter().string(from: Date()),
            "name": exception.name.rawValue,
            "reason": LogRedactor.redact(exception.reason ?? "Unknown"),
            "image_uuid": img.uuid,
            "image_slide": img.slide,
            "image_base": img.baseAddressHex,
            "callStackReturnAddresses": hexAddresses,
            "breadcrumbs": recentBreadcrumbs
        ]

        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) {
            let epoch = Int64(Date().timeIntervalSince1970)
            let url = logsDirectoryURL.appendingPathComponent("crash_exception_\(epoch).json")
            try? data.write(to: url, options: [.atomic])
        }

        // Prevent trailing SIGABRT from emitting a duplicate crash_signal_*.raw file
        qx_crash_mark_exception_captured()
    }

    // MARK: - FOOM Sentinel Lifecycle

    public func updateFOOMSentinel(lifecycleState: String) {
        // Ignore iOS ActivePrewarm == "1" until app genuinely enters .active
        if ProcessInfo.processInfo.environment["ActivePrewarm"] == "1" && lifecycleState != "active" {
            return
        }

        var bootBuf = [CChar](repeating: 0, count: 128)
        let hasBoot = qx_crash_get_boot_session_uuid(&bootBuf, bootBuf.count)
        let bootUUID = hasBoot ? String(cString: bootBuf) : "UNKNOWN_BOOT"

        var physFootprint: UInt64 = 0
        var availMem: UInt64 = 0
        _ = qx_crash_get_memory_footprint(&physFootprint, &availMem)

        #if targetEnvironment(simulator)
        let highPressure = false
        #else
        let totalBudget = physFootprint &+ availMem
        let highPressure = (availMem > 0 && totalBudget > 0)
            ? (Double(physFootprint) > 0.70 * Double(totalBudget))
            : false
        #endif

        let info = Bundle.main.infoDictionary
        let record = FOOMSentinelRecord(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            buildNumber: info?["CFBundleVersion"] as? String ?? "1",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            bootSessionUUID: bootUUID,
            lifecycleState: lifecycleState,
            physFootprintBytes: physFootprint,
            availableMemoryBytes: availMem,
            highMemoryPressure: highPressure,
            debuggerAttached: qx_crash_is_debugger_attached(),
            updatedAt: Date()
        )

        let url = sentinelURL
        let enc = encoder
        ioQueue.async {
            if let data = try? enc.encode(record) {
                try? data.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
            }
        }
    }

    /// Evaluates a prior FOOM sentinel record deterministically (also testable directly in unit tests).
    public static func evaluatePriorSentinel(
        prior: FOOMSentinelRecord,
        currentAppVersion: String,
        currentBuildNumber: String,
        currentOSVersion: String,
        currentBootUUID: String,
        debuggerAttachedNow: Bool
    ) -> PreviousCrashNotice? {
        // Suppress alerts on clean exit, build/OS change, boot UUID change, or debugger attached
        guard prior.lifecycleState != "clean_exit" && prior.lifecycleState != "background" else {
            return nil
        }
        guard prior.appVersion == currentAppVersion,
              prior.buildNumber == currentBuildNumber,
              prior.osVersion == currentOSVersion,
              prior.bootSessionUUID == currentBootUUID,
              !prior.debuggerAttached,
              !debuggerAttachedNow else {
            return nil
        }

        if prior.lifecycleState == "inactive" {
            return PreviousCrashNotice(
                id: "foom-inactive-\(Int(prior.updatedAt.timeIntervalSince1970))",
                kind: "UNCLEAN_EXIT",
                severity: .warn,
                summary: "Previous session terminated while inactive (downgraded to WARN).",
                fileName: "foom_sentinel.json",
                detectedAt: prior.updatedAt
            )
        }

        if prior.lifecycleState == "active" {
            let memMB = Double(prior.physFootprintBytes) / (1024.0 * 1024.0)
            let suffix = prior.highMemoryPressure
                ? String(format: "High memory pressure (%.1f MB footprint).", memMB)
                : String(format: "Active session ended unexpectedly (%.1f MB footprint).", memMB)
            return PreviousCrashNotice(
                id: "foom-active-\(Int(prior.updatedAt.timeIntervalSince1970))",
                kind: "FOOM_SUSPECTED",
                severity: prior.highMemoryPressure ? .critical : .warn,
                summary: "Possible Foreground OOM / Watchdog kill: \(suffix)",
                fileName: "foom_sentinel.json",
                detectedAt: prior.updatedAt
            )
        }
        return nil
    }

    private func inspectPreviousSessionArtifacts() {
        let fm = FileManager.default
        var notices: [PreviousCrashNotice] = []

        if let files = try? fm.contentsOfDirectory(at: logsDirectoryURL, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for url in files {
                let name = url.lastPathComponent
                if name.hasPrefix("crash_signal_") && name.hasSuffix(".raw") {
                    let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                    let sigLine = text.split(separator: "\n").first { $0.hasPrefix("signal_name=") } ?? "signal_name=UNKNOWN"
                    notices.append(PreviousCrashNotice(
                        id: name,
                        kind: "POSIX_SIGNAL",
                        severity: .critical,
                        summary: "Native POSIX crash captured (\(sigLine))",
                        fileName: name,
                        detectedAt: (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    ))
                } else if name.hasPrefix("crash_exception_") && name.hasSuffix(".json") {
                    notices.append(PreviousCrashNotice(
                        id: name,
                        kind: "NS_EXCEPTION",
                        severity: .critical,
                        summary: "Uncaught NSException captured in \(name)",
                        fileName: name,
                        detectedAt: (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                    ))
                }
            }
        }

        if let sentinelData = try? Data(contentsOf: sentinelURL),
           let prior = try? decoder.decode(FOOMSentinelRecord.self, from: sentinelData) {
            var bootBuf = [CChar](repeating: 0, count: 128)
            let hasBoot = qx_crash_get_boot_session_uuid(&bootBuf, bootBuf.count)
            let curBoot = hasBoot ? String(cString: bootBuf) : "UNKNOWN_BOOT"
            let info = Bundle.main.infoDictionary
            if let notice = Self.evaluatePriorSentinel(
                prior: prior,
                currentAppVersion: info?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                currentBuildNumber: info?["CFBundleVersion"] as? String ?? "1",
                currentOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                currentBootUUID: curBoot,
                debuggerAttachedNow: qx_crash_is_debugger_attached()
            ) {
                notices.append(notice)
            }
        }

        let sortedNotices = notices.sorted { $0.detectedAt > $1.detectedAt }
        stateLock.withLock { state in
            state.previousCrashNotices = sortedNotices
        }
    }

    private func pruneOldCrashFiles() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: logsDirectoryURL, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let crashFiles = urls.filter {
            let n = $0.lastPathComponent
            return (n.hasPrefix("crash_signal_") && n.hasSuffix(".raw"))
                || (n.hasPrefix("crash_exception_") && n.hasSuffix(".json"))
        }.sorted { lhs, rhs in
            let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return ld > rd
        }

        if crashFiles.count > Self.maxCrashFiles {
            for old in crashFiles.dropFirst(Self.maxCrashFiles) {
                try? fm.removeItem(at: old)
            }
        }
    }

    // MARK: - Structured Logging Front-End (Synchronous nonisolated)

    public var verboseTraceEnabled: Bool {
        get { stateLock.withLock { $0.verboseTraceEnabled } }
        set { stateLock.withLock { $0.verboseTraceEnabled = newValue } }
    }

    public func updateTelemetryContext(_ mutate: @Sendable (inout ForensicTelemetryContext) -> Void) {
        stateLock.withLock { state in
            mutate(&state.telemetryContext)
        }
    }

    public func recordRedactedWSPreview(_ redactedPreview: String) {
        let safe = LogRedactor.redact(redactedPreview, maxLength: 240)
        stateLock.withLock { state in
            state.recentRedactedWSFrames.append(safe)
            if state.recentRedactedWSFrames.count > 25 {
                state.recentRedactedWSFrames.removeFirst(state.recentRedactedWSFrames.count - 25)
            }
        }
    }

    public func recordLatestDecisionTrace(_ trace: SignalDecisionTrace) {
        let enc = encoder
        if let data = try? enc.encode(trace), let json = String(data: data, encoding: .utf8) {
            stateLock.withLock { state in
                state.latestDecisionTraceJSON = json
            }
        }
    }

    public func log(
        level: ForensicLogLevel,
        subsystem: String,
        message: String,
        metadata: [String: String] = [:],
        fileID: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        logAuto(level: level, subsystem: subsystem, message, metadata: metadata, fileID: fileID, function: function, line: line)
    }

    public func logAuto(
        level: ForensicLogLevel,
        subsystem: String,
        _ message: @autoclosure () -> String,
        metadata: [String: String] = [:],
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        fileID: String = #fileID,
        function: String = #function,
        line: Int = #line
    ) {
        let allowVerbose = stateLock.withLock { $0.verboseTraceEnabled }
        if level == .debug && !allowVerbose {
            return
        }

        // Synchronously evaluate @autoclosure after verbosity gate
        let rawMsg = message()
        let safeMsg = LogRedactor.redact(rawMsg, maxLength: 512)
        let safeMeta = LogRedactor.redactMetadata(metadata)

        let record = ForensicLogRecord(
            timestamp: Date(),
            monotonicNs: MonotonicClock.nowNanoseconds(),
            isMainThread: pthread_main_np() != 0,
            level: level,
            subsystem: subsystem,
            message: safeMsg,
            metadata: safeMeta,
            fileID: fileID,
            function: function,
            line: line,
            errorDomain: errorDomain,
            errorCode: errorCode
        )

        let (shouldImmediateFlush, shouldScheduleTimer): (Bool, Bool) = stateLock.withLock { state in
            state.breadcrumbs.append(record)
            if state.breadcrumbs.count > 200 {
                state.breadcrumbs.removeFirst(state.breadcrumbs.count - 200)
            }
            state.pendingWriteQueue.append(record)
            if state.pendingWriteQueue.count > 500 {
                state.pendingWriteQueue.removeFirst(state.pendingWriteQueue.count - 500)
            }
            state.totalLogged24h += 1
            if level == .warn { state.warnCount24h += 1 }
            if level >= .error {
                state.errorCount24h += 1
                if let fp = record.fingerprint {
                    let prev = state.errorCountsByFingerprint[fp]
                    state.errorCountsByFingerprint[fp] = ErrorGroupSummary(
                        fingerprint: fp,
                        subsystem: subsystem,
                        sampleMessage: safeMsg,
                        count: (prev?.count ?? 0) + 1,
                        lastSeen: record.timestamp,
                        lastLine: line
                    )
                }
            }
            if level >= .error {
                return (true, false)
            } else if !state.flushTimerScheduled {
                state.flushTimerScheduled = true
                return (false, true)
            }
            return (false, false)
        }

        // Mirror to os.Logger with privacy: .public strictly AFTER redaction
        switch level {
        case .debug:
            osLogger.debug("[\(subsystem, privacy: .public)] \(safeMsg, privacy: .public)")
        case .info:
            osLogger.info("[\(subsystem, privacy: .public)] \(safeMsg, privacy: .public)")
        case .warn:
            osLogger.warning("[\(subsystem, privacy: .public)] \(safeMsg, privacy: .public)")
        case .error:
            osLogger.error("[\(subsystem, privacy: .public)] \(safeMsg, privacy: .public)")
        case .critical:
            osLogger.critical("[\(subsystem, privacy: .public)] \(safeMsg, privacy: .public)")
        }

        if shouldImmediateFlush {
            flushAsync()
        } else if shouldScheduleTimer {
            ioQueue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                self?.stateLock.withLock { $0.flushTimerScheduled = false }
                self?.drainPendingToDisk()
            }
        }
    }

    public func flushAsync(completion: (@Sendable () -> Void)? = nil) {
        ioQueue.async { [weak self] in
            self?.drainPendingToDisk()
            completion?()
        }
    }

    public func flushSyncForTests() {
        ioQueue.sync {
            self.drainPendingToDisk()
        }
    }

    @MainActor
    public func flushForBackgroundEntry() {
        updateFOOMSentinel(lifecycleState: "background")
        let invalidRaw = UIBackgroundTaskIdentifier.invalid.rawValue
        let taskIdLock = OSAllocatedUnfairLock<Int>(initialState: invalidRaw)

        let finishTask: @MainActor @Sendable () -> Void = {
            let currentRaw = taskIdLock.withLock { id -> Int in
                let prev = id
                id = invalidRaw
                return prev
            }
            if currentRaw != invalidRaw {
                UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: currentRaw))
            }
        }

        let startedId = UIApplication.shared.beginBackgroundTask(withName: "ConfluenceQX.ForensicFlush") {
            Task { @MainActor in
                finishTask()
            }
        }
        let startedRaw = startedId.rawValue
        taskIdLock.withLock { $0 = startedRaw }

        flushAsync {
            Task { @MainActor in
                finishTask()
            }
        }
    }

    // MARK: - Rolling JSONL Disk Writer (5 x 2 MB = 10 MB; Dir Cap 15 MB)

    private func drainPendingToDisk() {
        let batch: [ForensicLogRecord] = stateLock.withLock { state in
            guard !state.pendingWriteQueue.isEmpty else { return [] }
            let items = state.pendingWriteQueue
            state.pendingWriteQueue.removeAll(keepingCapacity: true)
            return items
        }
        guard !batch.isEmpty else { return }

        var payloadData = Data()
        for record in batch {
            if let lineData = try? encoder.encode(record) {
                payloadData.append(lineData)
                payloadData.append(0x0A) // '\n'
            }
        }
        guard !payloadData.isEmpty else { return }

        let activeURL = logsDirectoryURL.appendingPathComponent("forensic_0.jsonl")
        rotateIfNeeded(activeURL: activeURL, incomingBytes: payloadData.count)

        let fm = FileManager.default
        if !fm.fileExists(atPath: activeURL.path) {
            fm.createFile(atPath: activeURL.path, contents: nil, attributes: [
                .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
            ])
        }

        if let handle = try? FileHandle(forWritingTo: activeURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: payloadData)
        }

        enforceCombinedDirectoryCap()
    }

    private func rotateIfNeeded(activeURL: URL, incomingBytes: Int) {
        let fm = FileManager.default
        let currentSize = (try? fm.attributesOfItem(atPath: activeURL.path)[.size] as? Int) ?? 0
        guard currentSize + incomingBytes > Self.maxFileBytes else { return }

        // Shift forensic_3 -> forensic_4, ..., forensic_0 -> forensic_1
        for idx in stride(from: Self.maxRollingFiles - 2, through: 0, by: -1) {
            let src = logsDirectoryURL.appendingPathComponent("forensic_\(idx).jsonl")
            let dst = logsDirectoryURL.appendingPathComponent("forensic_\(idx + 1).jsonl")
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: dst)
            }
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: dst)
            }
        }
    }

    private func enforceCombinedDirectoryCap() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: logsDirectoryURL, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else {
            return
        }
        var total = 0
        var sized: [(url: URL, size: Int, date: Date)] = []
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = vals?.fileSize ?? 0
            let dt = vals?.contentModificationDate ?? .distantPast
            total += sz
            sized.append((url, sz, dt))
        }
        guard total > Self.maxCombinedDirBytes else { return }

        // Evict oldest rolling log files first while preserving foom_sentinel.json
        let removable = sized
            .filter { $0.url.lastPathComponent != "foom_sentinel.json" && $0.url.lastPathComponent != "forensic_0.jsonl" }
            .sorted { $0.date < $1.date }

        for item in removable {
            if total <= Self.maxCombinedDirBytes { break }
            try? fm.removeItem(at: item.url)
            total -= item.size
        }
    }

    // MARK: - Analyzer Readouts, Clear Logs & Antigravity Digest

    public struct AnalyzerSnapshot: Sendable {
        public let totalLogged24h: Int
        public let errorCount24h: Int
        public let warnCount24h: Int
        public let errorGroups: [ErrorGroupSummary]
        public let breadcrumbs: [ForensicLogRecord]
        public let previousCrashNotices: [PreviousCrashNotice]
        public let telemetryContext: ForensicTelemetryContext
        public let binaryIdentity: BinaryImageIdentity
    }

    public func analyzerSnapshot() -> AnalyzerSnapshot {
        let img = binaryImageIdentity()
        return stateLock.withLock { state in
            AnalyzerSnapshot(
                totalLogged24h: state.totalLogged24h,
                errorCount24h: state.errorCount24h,
                warnCount24h: state.warnCount24h,
                errorGroups: state.errorCountsByFingerprint.values.sorted { $0.lastSeen > $1.lastSeen },
                breadcrumbs: state.breadcrumbs,
                previousCrashNotices: state.previousCrashNotices,
                telemetryContext: state.telemetryContext,
                binaryIdentity: img
            )
        }
    }

    public func clearAllLogs() {
        stateLock.withLock { state in
            state.breadcrumbs.removeAll()
            state.pendingWriteQueue.removeAll()
            state.errorCountsByFingerprint.removeAll()
            state.previousCrashNotices.removeAll()
            state.recentRedactedWSFrames.removeAll()
            state.totalLogged24h = 0
            state.errorCount24h = 0
            state.warnCount24h = 0
        }
        let dir = logsDirectoryURL
        ioQueue.async {
            let fm = FileManager.default
            if let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for url in urls where url.lastPathComponent != "foom_sentinel.json" {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    /// Generates a section-aware Antigravity Markdown Digest guaranteed `<= 150 KB` by `utf8.count`.
    public func buildAntigravityMarkdownDigest() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        let gitSha = info?["GIT_COMMIT_SHA"] as? String ?? "local-dev"
        let img = binaryImageIdentity()

        let (ctx, notices, groups, crumbs, wsFrames, traceJSON) = stateLock.withLock { s in
            (
                s.telemetryContext,
                s.previousCrashNotices,
                s.errorCountsByFingerprint.values.sorted { $0.count > $1.count },
                Array(s.breadcrumbs.suffix(60)),
                Array(s.recentRedactedWSFrames.suffix(15)),
                s.latestDecisionTraceJSON
            )
        }

        var headerSection = """
        # Confluence QX Forensic Digest
        - **App:** v\(version) (\(build)) · Commit `\(gitSha)`
        - **Image UUID:** `\(img.uuid)` · Slide `\(img.slide)` · Base `\(img.baseAddressHex)`
        - **Context:** Symbol=`\(ctx.activeSymbolId)` Mode=`\(ctx.activeMode)` Host=`\(ctx.activeURLHost)` Hook=`\(ctx.proxyHookInstalled ? "YES" : "NO")`
        - **Config Hash:** `\(ctx.configSnapshotHash)`
        - **Latest Signal:** \(ctx.latestSignalSummary)

        """

        var crashSection = "## Crashes & FOOM Notices (\(notices.count))\n"
        if notices.isEmpty {
            crashSection += "- None detected.\n\n"
        } else {
            for n in notices.prefix(10) {
                crashSection += "- [\(n.severity.rawValue)] `\(n.kind)`: \(n.summary)\n"
            }
            crashSection += "\n"
        }

        var errorSection = "## Top Error Groups (\(groups.count))\n"
        if groups.isEmpty {
            errorSection += "- Zero runtime errors.\n\n"
        } else {
            for g in groups.prefix(15) {
                errorSection += "- (`x\(g.count)`) `\(g.fingerprint)` L\(g.lastLine): \(g.sampleMessage)\n"
            }
            errorSection += "\n"
        }

        var crumbSection = "## Recent Breadcrumbs (\(crumbs.count))\n```text\n"
        let iso = ISO8601DateFormatter()
        for c in crumbs {
            crumbSection += "\(iso.string(from: c.timestamp)) [\(c.level.rawValue)] [\(c.subsystem)] \(c.message)\n"
        }
        crumbSection += "```\n\n"

        var wsSection = "## Redacted WebSocket Previews (\(wsFrames.count))\n```text\n"
        for f in wsFrames {
            wsSection += "\(f)\n"
        }
        wsSection += "```\n\n"

        var traceSection = "## Latest SignalDecisionTrace\n```json\n\(traceJSON ?? "{}")\n```\n"

        // Section-aware pruning to stay strictly <= 150 KB UTF-8
        func assemble() -> String {
            headerSection + crashSection + errorSection + crumbSection + wsSection + traceSection
        }

        var digest = assemble()
        if digest.utf8.count > Self.maxDigestBytes {
            traceSection = "## Latest SignalDecisionTrace\n_(Pruned to respect 150 KB cap)_\n"
            digest = assemble()
        }
        if digest.utf8.count > Self.maxDigestBytes {
            wsSection = "## Redacted WebSocket Previews\n_(Pruned to respect 150 KB cap)_\n"
            digest = assemble()
        }
        if digest.utf8.count > Self.maxDigestBytes {
            crumbSection = "## Recent Breadcrumbs (Last 20)\n```text\n"
            for c in crumbs.suffix(20) {
                crumbSection += "\(iso.string(from: c.timestamp)) [\(c.level.rawValue)] \(c.message)\n"
            }
            crumbSection += "```\n"
            digest = assemble()
        }
        if digest.utf8.count > Self.maxDigestBytes {
            // Final hard UTF-8 byte boundary trim
            let utf8Prefix = digest.utf8.prefix(Self.maxDigestBytes - 32)
            digest = String(decoding: utf8Prefix, as: UTF8.self) + "\n...[TRUNCATED]"
        }
        return digest
    }

    /// Snapshots logs safely on the serial utility queue into `tmp/ForensicExports/` for lazy ShareLink export.
    public func createExportSnapshotFile() throws -> URL {
        let digest = buildAntigravityMarkdownDigest()
        let outDir = exportsDirectoryURL
        let logsDir = logsDirectoryURL

        return try ioQueue.sync {
            self.drainPendingToDisk()
            let fm = FileManager.default
            try fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            let stamp = Int64(Date().timeIntervalSince1970)
            let outURL = outDir.appendingPathComponent("ConfluenceQX_Forensic_\(stamp).md")

            var combined = digest + "\n\n## Rolling JSONL Tail (forensic_0.jsonl)\n```jsonl\n"
            let log0 = logsDir.appendingPathComponent("forensic_0.jsonl")
            if let data = try? Data(contentsOf: log0), let txt = String(data: data.suffix(32_768), encoding: .utf8) {
                combined += txt
            }
            combined += "\n```\n"
            try Data(combined.utf8).write(to: outURL, options: [.atomic])
            return outURL
        }
    }
}

// MARK: - Lazy Transferable FileRepresentation for ShareLink

public struct ForensicLogExportBundle: Transferable, Sendable {
    public init() {}

    public static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            let url = try ForensicLogger.shared.createExportSnapshotFile()
            return SentTransferredFile(url)
        }
    }
}
