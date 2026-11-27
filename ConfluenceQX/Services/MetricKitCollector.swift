import Foundation
import MetricKit
import QXSignalEngine

/// Strongly retained NSObject singleton collecting opportunistic MetricKit metrics & diagnostics
/// with separate rolling caps (max 5 metrics, max 5 diagnostics) under Class C protection.
public final class MetricKitCollector: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    public static let shared = MetricKitCollector()

    public static let maxMetricFiles = 5
    public static let maxDiagnosticFiles = 5

    private let ioQueue = DispatchQueue(label: "com.zayn9815.confluenceqx.metrickit", qos: .utility)
    private var isSubscribed = false

    private override init() {
        super.init()
    }

    public func startIfNeeded() {
        guard !isSubscribed else { return }
        isSubscribed = true
        ForensicLogger.prepareProtectedDirectory(ForensicLogger.shared.metricKitDirectoryURL)
        MXMetricManager.shared.add(self)
    }

    public func stop() {
        guard isSubscribed else { return }
        isSubscribed = false
        MXMetricManager.shared.remove(self)
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        let dir = ForensicLogger.shared.metricKitDirectoryURL
        let rawPayloads = payloads.map { $0.jsonRepresentation() }
        ioQueue.async {
            let stamp = Int64(Date().timeIntervalSince1970)
            for (idx, data) in rawPayloads.enumerated() {
                let url = dir.appendingPathComponent("metric_\(stamp)_\(idx).json")
                try? data.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
            }
            Self.pruneFiles(in: dir, prefix: "metric_", keepLast: Self.maxMetricFiles)
        }
        ForensicLogger.shared.log(
            level: .info,
            subsystem: "MetricKit",
            message: "Received \(payloads.count) MXMetricPayload(s)"
        )
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let dir = ForensicLogger.shared.metricKitDirectoryURL
        let rawPayloads = payloads.map { $0.jsonRepresentation() }
        ioQueue.async {
            let stamp = Int64(Date().timeIntervalSince1970)
            for (idx, data) in rawPayloads.enumerated() {
                let url = dir.appendingPathComponent("diagnostic_\(stamp)_\(idx).json")
                try? data.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: url.path
                )
            }
            Self.pruneFiles(in: dir, prefix: "diagnostic_", keepLast: Self.maxDiagnosticFiles)
        }
        ForensicLogger.shared.log(
            level: .warn,
            subsystem: "MetricKit",
            message: "Received \(payloads.count) MXDiagnosticPayload(s)"
        )
    }

    private static func pruneFiles(in directory: URL, prefix: String, keepLast: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }

        let matched = urls
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ld > rd
            }

        if matched.count > keepLast {
            for old in matched.dropFirst(keepLast) {
                try? fm.removeItem(at: old)
            }
        }
    }
}
