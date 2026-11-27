import Foundation
import SwiftData
import QXSignalEngine

// MARK: - Grading Source Enum (Primitive-Backed)

public enum JournalGradingSource: String, Codable, Sendable, Equatable {
    case pending = "PENDING"
    case wsOrderClosed = "WS_ORDER_CLOSED"
    case candleAggregator = "CANDLE_AGGREGATOR"
    case manualOverride = "MANUAL_OVERRIDE"
    case aborted = "ABORTED"
}

// MARK: - SwiftData VersionedSchema V1 (iOS 17 Safe — Primitives Only for #Predicate)

public enum JournalSchemaV1: VersionedSchema {
    public static var versionIdentifier: Schema.Version { Schema.Version(1, 0, 0) }
    public static var models: [any PersistentModel.Type] { [JournalTradeRecord.self] }

    @Model
    public final class JournalTradeRecord {
        public var id: UUID
        public var dedupKey: String
        public var symbolId: String
        public var displayName: String
        public var modeRaw: String
        public var directionRaw: String
        public var wasStrong: Bool
        public var expirySeconds: Int
        public var entryEpochSeconds: Int64
        public var expiryEpochSeconds: Int64
        public var quotedDecimals: Int
        public var entryPricePips: Int64
        public var exitPricePips: Int64
        public var rawScore: Double
        public var calibratedPWin: Double
        public var payoutRate: Double
        public var expectedValue: Double
        public var alignedStrategyIDsCSV: String
        public var configSnapshotHash: String
        public var outcomeRaw: String
        public var gradingSourceRaw: String
        public var abortReason: String
        public var loggedAt: Date
        public var gradedAt: Date?

        public init(
            id: UUID = UUID(),
            dedupKey: String,
            symbolId: String,
            displayName: String,
            modeRaw: String,
            directionRaw: String,
            wasStrong: Bool,
            expirySeconds: Int,
            entryEpochSeconds: Int64,
            expiryEpochSeconds: Int64,
            quotedDecimals: Int,
            entryPricePips: Int64 = 0,
            exitPricePips: Int64 = 0,
            rawScore: Double,
            calibratedPWin: Double,
            payoutRate: Double,
            expectedValue: Double,
            alignedStrategyIDsCSV: String,
            configSnapshotHash: String,
            outcomeRaw: String,
            gradingSourceRaw: String = JournalGradingSource.pending.rawValue,
            abortReason: String = "",
            loggedAt: Date = Date(),
            gradedAt: Date? = nil
        ) {
            self.id = id
            self.dedupKey = dedupKey
            self.symbolId = symbolId
            self.displayName = displayName
            self.modeRaw = modeRaw
            self.directionRaw = directionRaw
            self.wasStrong = wasStrong
            self.expirySeconds = expirySeconds
            self.entryEpochSeconds = entryEpochSeconds
            self.expiryEpochSeconds = expiryEpochSeconds
            self.quotedDecimals = quotedDecimals
            self.entryPricePips = entryPricePips
            self.exitPricePips = exitPricePips
            self.rawScore = rawScore
            self.calibratedPWin = calibratedPWin
            self.payoutRate = payoutRate
            self.expectedValue = expectedValue
            self.alignedStrategyIDsCSV = alignedStrategyIDsCSV
            self.configSnapshotHash = configSnapshotHash
            self.outcomeRaw = outcomeRaw
            self.gradingSourceRaw = gradingSourceRaw
            self.abortReason = abortReason
            self.loggedAt = loggedAt
            self.gradedAt = gradedAt
        }

        public var mode: MarketMode {
            MarketMode(rawValue: modeRaw) ?? .live
        }

        public var direction: TradeDirection {
            TradeDirection(rawValue: directionRaw) ?? .call
        }

        public var outcome: JournalOutcomeKind {
            JournalOutcomeKind(rawValue: outcomeRaw) ?? .unverified
        }

        public var gradingSource: JournalGradingSource {
            JournalGradingSource(rawValue: gradingSourceRaw) ?? .pending
        }

        public var alignedStrategyIDs: [String] {
            alignedStrategyIDsCSV.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        }

        public var isLockedByManualOverride: Bool {
            gradingSourceRaw == JournalGradingSource.manualOverride.rawValue
        }

        public func toDTO() -> JournalOutcomeDTO {
            JournalOutcomeDTO(
                id: id,
                symbolId: symbolId,
                mode: mode,
                wasStrong: wasStrong,
                rawScore: rawScore,
                calibratedPWin: calibratedPWin,
                payoutRate: payoutRate,
                outcome: outcome,
                alignedStrategyIDs: alignedStrategyIDs,
                loggedAt: loggedAt
            )
        }
    }
}

public typealias JournalTradeRecord = JournalSchemaV1.JournalTradeRecord

// MARK: - Resilient ModelContainer Factory (Quarantine + Retry + In-Memory Fallback — Never fatalError)

public struct JournalContainerResult: Sendable {
    public let container: ModelContainer
    public let usedInMemoryFallback: Bool
    public let recoveryBannerMessage: String?
}

public enum JournalContainerFactory {
    public static func makePersistentContainer(
        storeFileName: String = "ConfluenceQXJournalV1.store",
        baseDirectoryURL: URL? = nil,
        logger: ForensicLogger = .shared
    ) -> JournalContainerResult {
        let schema = Schema(versionedSchema: JournalSchemaV1.self)
        let fm = FileManager.default
        let appSupport = baseDirectoryURL
            ?? (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)

        try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
        let storeURL = appSupport.appendingPathComponent(storeFileName)
        let config = ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)

        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            return JournalContainerResult(container: container, usedInMemoryFallback: false, recoveryBannerMessage: nil)
        } catch {
            logger.logAuto(
                level: .error,
                subsystem: "SwiftData",
                "Initial persistent ModelContainer failed (\(error.localizedDescription)); quarantining store & retrying once"
            )
            quarantineStoreFiles(at: storeURL)

            do {
                let retryContainer = try ModelContainer(for: schema, configurations: [config])
                return JournalContainerResult(
                    container: retryContainer,
                    usedInMemoryFallback: false,
                    recoveryBannerMessage: "Journal database was reset after corruption recovery."
                )
            } catch {
                logger.logAuto(
                    level: .critical,
                    subsystem: "SwiftData",
                    "Retry ModelContainer failed (\(error.localizedDescription)); falling back to in-memory store"
                )
                let fallback = makeInMemoryContainer()
                return JournalContainerResult(
                    container: fallback,
                    usedInMemoryFallback: true,
                    recoveryBannerMessage: "Journal running in temporary memory mode (disk unavailable)."
                )
            }
        }
    }

    public static func makeInMemoryContainer() -> ModelContainer {
        let schema = Schema(versionedSchema: JournalSchemaV1.self)
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        do {
            return try ModelContainer(for: schema, configurations: [config])
        } catch {
            preconditionFailure("Unable to initialize in-memory SwiftData ModelContainer: \(error)")
        }
    }

    private static func quarantineStoreFiles(at storeURL: URL) {
        let fm = FileManager.default
        let paths = [
            storeURL.path,
            storeURL.path + "-wal",
            storeURL.path + "-shm"
        ]
        for path in paths {
            if fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
        }
    }
}
