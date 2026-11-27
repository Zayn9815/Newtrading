import XCTest
@testable import ConfluenceQX
import QXSignalEngine

final class ForensicLoggerTests: XCTestCase {

    func testLoggerRedactionPersistenceAndDigestCap() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("qx_forensic_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = ForensicLogger(baseDirectoryURL: tempDir, installCrashHandlers: false, subsystemName: "com.zayn9815.confluenceqx.tests")
        logger.verboseTraceEnabled = true

        // Log sensitive payload -> verify redacted on disk & breadcrumbs
        logger.log(
            level: .error,
            subsystem: "Bridge",
            message: #"Auth failed ssid="secretToken999" liveBalance: 4321.10 email=user@test.com"#,
            metadata: ["token": "shouldBeHidden", "pair": "EURUSD_OTC"]
        )
        logger.flushSyncForTests()

        let logFile = logger.logsDirectoryURL.appendingPathComponent("forensic_0.jsonl")
        let diskText = try String(contentsOf: logFile, encoding: .utf8)
        XCTAssertFalse(diskText.contains("secretToken999"))
        XCTAssertFalse(diskText.contains("4321.10"))
        XCTAssertFalse(diskText.contains("user@test.com"))
        XCTAssertFalse(diskText.contains("shouldBeHidden"))
        XCTAssertTrue(diskText.contains("EURUSD_OTC"))

        // Verify error grouping
        let snap = logger.analyzerSnapshot()
        XCTAssertEqual(snap.errorCount24h, 1)
        XCTAssertEqual(snap.errorGroups.count, 1)

        // Verify Antigravity Markdown Digest stays strictly <= 150 KB
        for i in 0..<80 {
            logger.log(level: .info, subsystem: "Load", message: "Breadcrumb \(i) " + String(repeating: "x", count: 200))
        }
        let digest = logger.buildAntigravityMarkdownDigest()
        XCTAssertLessThanOrEqual(digest.utf8.count, ForensicLogger.maxDigestBytes)
        XCTAssertTrue(digest.contains("# Confluence QX Forensic Digest"))
    }

    func testFOOMSentinelEvaluationRules() {
        let baseRecord = FOOMSentinelRecord(
            appVersion: "1.0.0",
            buildNumber: "1",
            osVersion: "Version 17.5",
            bootSessionUUID: "BOOT-1111",
            lifecycleState: "active",
            physFootprintBytes: 320 * 1024 * 1024,
            availableMemoryBytes: 80 * 1024 * 1024,
            highMemoryPressure: true,
            debuggerAttached: false,
            updatedAt: Date()
        )

        // Active + high memory pressure + matching build/OS/boot -> CRITICAL FOOM notice
        let foom = ForensicLogger.evaluatePriorSentinel(
            prior: baseRecord,
            currentAppVersion: "1.0.0",
            currentBuildNumber: "1",
            currentOSVersion: "Version 17.5",
            currentBootUUID: "BOOT-1111",
            debuggerAttachedNow: false
        )
        XCTAssertEqual(foom?.kind, "FOOM_SUSPECTED")
        XCTAssertEqual(foom?.severity, .critical)

        // Boot UUID changed (device rebooted) -> suppressed
        let afterReboot = ForensicLogger.evaluatePriorSentinel(
            prior: baseRecord,
            currentAppVersion: "1.0.0",
            currentBuildNumber: "1",
            currentOSVersion: "Version 17.5",
            currentBootUUID: "BOOT-2222",
            debuggerAttachedNow: false
        )
        XCTAssertNil(afterReboot)

        // Build changed (app updated) -> suppressed
        let afterUpdate = ForensicLogger.evaluatePriorSentinel(
            prior: baseRecord,
            currentAppVersion: "1.0.1",
            currentBuildNumber: "2",
            currentOSVersion: "Version 17.5",
            currentBootUUID: "BOOT-1111",
            debuggerAttachedNow: false
        )
        XCTAssertNil(afterUpdate)

        // Inactive unclean exit -> downgraded to WARN
        let inactiveRecord = FOOMSentinelRecord(
            appVersion: "1.0.0",
            buildNumber: "1",
            osVersion: "Version 17.5",
            bootSessionUUID: "BOOT-1111",
            lifecycleState: "inactive",
            physFootprintBytes: 100 * 1024 * 1024,
            availableMemoryBytes: 300 * 1024 * 1024,
            highMemoryPressure: false,
            debuggerAttached: false,
            updatedAt: Date()
        )
        let inactiveNotice = ForensicLogger.evaluatePriorSentinel(
            prior: inactiveRecord,
            currentAppVersion: "1.0.0",
            currentBuildNumber: "1",
            currentOSVersion: "Version 17.5",
            currentBootUUID: "BOOT-1111",
            debuggerAttachedNow: false
        )
        XCTAssertEqual(inactiveNotice?.kind, "UNCLEAN_EXIT")
        XCTAssertEqual(inactiveNotice?.severity, .warn)
    }
}
