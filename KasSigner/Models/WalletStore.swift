import Foundation
import Security

final class ProtectedWalletStorage {
    static let shared = ProtectedWalletStorage()

    private let fileManager: FileManager
    let directoryURL: URL
    private let readData: (URL) throws -> Data

    init(
        fileManager: FileManager = .default,
        directoryURL: URL? = nil,
        readData: @escaping (URL) throws -> Data = { try Data(contentsOf: $0) }
    ) {
        self.readData = readData
        self.fileManager = fileManager
        self.directoryURL = directoryURL ?? fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
            .appending(path: "KasSigner", directoryHint: .isDirectory)
            .appending(path: "ProtectedWalletData", directoryHint: .isDirectory)
    }

    func load<Value: Decodable>(
        _ type: Value.Type,
        fileName: String
    ) -> Value? {
        guard let data = try? Data(contentsOf: fileURL(fileName)) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    func loadIfPresent<Value: Decodable>(
        _ type: Value.Type,
        fileName: String
    ) throws -> Value? {
        let url = fileURL(fileName)
        let data: Data
        do {
            data = try readData(url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // A protected file can appear unavailable while its directory is
            // locked. Prove absence before permitting legacy migration/new writes.
            do {
                let names = try fileManager.contentsOfDirectory(atPath: directoryURL.path)
                guard !names.contains(fileName) else { throw ReadFailure(code: error.code.rawValue) }
                return nil
            } catch let failure as ReadFailure { throw failure }
            catch let missing as CocoaError where missing.code == .fileReadNoSuchFile { return nil }
            catch { throw ReadFailure(code: (error as NSError).code) }
        } catch {
            throw ReadFailure(code: (error as NSError).code)
        }
        return try JSONDecoder().decode(type, from: data)
    }

    struct ReadFailure: LocalizedError {
        let code: Int
        var errorDescription: String? { "Protected storage is temporarily unreadable (code \(code)). Unlock the device and retry." }
    }

    struct SaveFailure: LocalizedError {
        let stage: String
        let code: Int
        var errorDescription: String? {
            "Protected storage failed while \(stage) (code \(code)). Unlock the device and retry."
        }
    }

    /// Keep the underlying stage/code without exposing file contents or paths.
    func saveVerified<Value: Encodable>(_ value: Value, fileName: String) throws {
        var stage = "preparing the protected directory"
        do {
            try prepareDirectory()
            stage = "encoding the saved data"
            let data = try JSONEncoder().encode(value)
            let url = fileURL(fileName)
            stage = "writing the protected file"
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            stage = "applying file protection and backup settings"
            try protectAndExcludeFromBackup(url)
            stage = "verifying the saved file"
            guard try Data(contentsOf: url) == data else { throw CocoaError(.fileReadCorruptFile) }
        } catch { throw SaveFailure(stage: stage, code: (error as NSError).code) }
    }

    @discardableResult
    func save<Value: Encodable>(_ value: Value, fileName: String) -> Bool {
        do { try saveVerified(value, fileName: fileName); return true }
        catch { return false }
    }

    func remove(fileName: String) {
        try? fileManager.removeItem(at: fileURL(fileName))
    }

    @discardableResult
    func removeAndVerify(fileName: String) -> Bool {
        let url = fileURL(fileName)
        do {
            if fileManager.fileExists(atPath: url.path) {
                try fileManager.removeItem(at: url)
            }
            return !fileManager.fileExists(atPath: url.path)
        } catch {
            return false
        }
    }

    func contains(fileName: String) -> Bool {
        fileManager.fileExists(atPath: fileURL(fileName).path)
    }

    private func fileURL(_ fileName: String) -> URL {
        directoryURL.appending(path: fileName, directoryHint: .notDirectory)
    }

    private func prepareDirectory() throws {
        try fileManager.createDirectory(
            at: directoryURL,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        try protectAndExcludeFromBackup(directoryURL)
    }

    private func protectAndExcludeFromBackup(_ url: URL) throws {
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try mutableURL.setResourceValues(values)
    }
}

private struct WalletPersistentState: Codable {
    var profiles: [WalletProfile] = []
    var selectedProfileID: UUID?
    var receiveIndices: [String: Int] = [:]
    var changeIndices: [String: Int] = [:]
    var usedChangeAddresses: [String: [String]] = [:]
    var usedReceiveAddresses: [String: [String]] = [:]
}

private struct WalletDeletionIntent: Codable, Equatable {
    let profileID: UUID
    let network: String
}

enum WalletDeletionResult: Equatable {
    case deleted
    case profilePersistenceFailed
    case seedCleanupPending
    case journalPersistenceFailed
}

enum WalletTransactionDirection: String, Codable, Equatable {
    case sent
    case received
}

enum WalletTransactionKind: String, Codable, Equatable {
    case sent
    case received
    case internalTransfer
}

enum WalletTransactionStatus: String, Codable, Equatable {
    case checking
    case pending
    case confirmed
}

enum WalletConfirmationPresentation: Equatable {
    case notAccepted
    case checking
    case count(UInt64)
    case confirmed
}

struct TransactionAcceptanceVerification: Codable, Equatable {
    let accepted: Bool
    let checkedAt: Date
}

struct WalletTransaction: Identifiable, Codable, Equatable {
    static let confirmationThreshold: UInt64 = 250

    let id: UUID
    let profileID: UUID
    let transactionID: String
    let destination: String
    let amountSompi: UInt64
    let feeSompi: UInt64
    let broadcastAt: Date
    let direction: WalletTransactionDirection
    let kind: WalletTransactionKind
    let status: WalletTransactionStatus
    let isLocallyBroadcast: Bool
    let reportedAcceptance: Bool?
    let acceptanceVerification: TransactionAcceptanceVerification?
    let acceptingBlockBlueScore: UInt64?
    let isCoinbase: Bool

    init(
        id: UUID = UUID(),
        profileID: UUID,
        transactionID: String,
        destination: String,
        amountSompi: UInt64,
        feeSompi: UInt64,
        broadcastAt: Date,
        direction: WalletTransactionDirection,
        kind: WalletTransactionKind? = nil,
        status: WalletTransactionStatus,
        acceptingBlockBlueScore: UInt64? = nil,
        isLocallyBroadcast: Bool = false,
        reportedAcceptance: Bool? = nil,
        acceptanceVerification: TransactionAcceptanceVerification? = nil,
        isCoinbase: Bool = false
    ) {
        self.id = id
        self.profileID = profileID
        self.transactionID = transactionID
        self.destination = destination
        self.amountSompi = amountSompi
        self.feeSompi = feeSompi
        self.broadcastAt = broadcastAt
        self.direction = direction
        self.kind = kind ?? (direction == .sent ? .sent : .received)
        self.status = status
        self.isLocallyBroadcast = isLocallyBroadcast
        self.reportedAcceptance = reportedAcceptance
        self.acceptanceVerification = acceptanceVerification
        self.acceptingBlockBlueScore = acceptingBlockBlueScore
        self.isCoinbase = isCoinbase
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case profileID
        case transactionID
        case destination
        case amountSompi
        case feeSompi
        case broadcastAt
        case direction
        case kind
        case status
        case acceptingBlockBlueScore
        case isLocallyBroadcast
        case reportedAcceptance
        case acceptanceVerification
        case isCoinbase
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        profileID = try container.decode(UUID.self, forKey: .profileID)
        transactionID = try container.decode(String.self, forKey: .transactionID)
        destination = try container.decode(String.self, forKey: .destination)
        amountSompi = try container.decode(UInt64.self, forKey: .amountSompi)
        feeSompi = try container.decode(UInt64.self, forKey: .feeSompi)
        broadcastAt = try container.decode(Date.self, forKey: .broadcastAt)
        direction = try container.decodeIfPresent(
            WalletTransactionDirection.self,
            forKey: .direction
        ) ?? .sent
        kind = try container.decodeIfPresent(
            WalletTransactionKind.self,
            forKey: .kind
        ) ?? (direction == .sent ? .sent : .received)
        reportedAcceptance = try container.decodeIfPresent(Bool.self, forKey: .reportedAcceptance)
        acceptanceVerification = try container.decodeIfPresent(TransactionAcceptanceVerification.self, forKey: .acceptanceVerification)
        isCoinbase = try container.decodeIfPresent(Bool.self, forKey: .isCoinbase) ?? false
        isLocallyBroadcast = try container.decodeIfPresent(Bool.self, forKey: .isLocallyBroadcast) ?? false
        let decodedStatus = try container.decodeIfPresent(
            WalletTransactionStatus.self,
            forKey: .status
        ) ?? .checking
        status = decodedStatus == .pending && !isLocallyBroadcast ? .checking : decodedStatus
        acceptingBlockBlueScore = try container.decodeIfPresent(
            UInt64.self,
            forKey: .acceptingBlockBlueScore
        )
    }

    func preservingID(_ id: UUID) -> WalletTransaction {
        WalletTransaction(
            id: id,
            profileID: profileID,
            transactionID: transactionID,
            destination: destination,
            amountSompi: amountSompi,
            feeSompi: feeSompi,
            broadcastAt: broadcastAt,
            direction: direction,
            kind: kind,
            status: status,
            acceptingBlockBlueScore: acceptingBlockBlueScore,
            isLocallyBroadcast: isLocallyBroadcast,
            reportedAcceptance: reportedAcceptance, acceptanceVerification: acceptanceVerification,
            isCoinbase: isCoinbase
        )
    }

    func preservingLocallyBroadcastInternalTransfer(from existing: WalletTransaction) -> WalletTransaction {
        let hasExactLocalTransferDetails = existing.kind == .internalTransfer
            || (existing.status == .pending && existing.amountSompi > 0)

        guard hasExactLocalTransferDetails,
              direction == .sent,
              amountSompi == 0,
              destination == "Self transfer" else {
            return preservingID(existing.id)
        }

        return WalletTransaction(
            id: existing.id,
            profileID: profileID,
            transactionID: transactionID,
            destination: "Internal Transfer",
            amountSompi: existing.amountSompi,
            feeSompi: feeSompi,
            broadcastAt: broadcastAt,
            direction: .sent,
            kind: .internalTransfer,
            status: status,
            acceptingBlockBlueScore: acceptingBlockBlueScore,
            isLocallyBroadcast: isLocallyBroadcast,
            reportedAcceptance: reportedAcceptance, acceptanceVerification: acceptanceVerification,
            isCoinbase: isCoinbase
        )
    }

    /// Coinbase records enter ordinary wallet history only after the same
    /// confirmation threshold used by their Confirmed status is reached.
    func isVisibleInTransactionHistory(currentBlueScore: UInt64?) -> Bool {
        guard isCoinbase else { return true }
        return direction == .received && amountSompi > 0 && reportedAcceptance != false
            && acceptanceVerification?.accepted != false
            && confirmationPresentation(currentBlueScore: currentBlueScore) == .confirmed
    }

    func identifyingCoinbase() -> WalletTransaction {
        WalletTransaction(id: id, profileID: profileID, transactionID: transactionID,
            destination: destination, amountSompi: amountSompi, feeSompi: feeSompi,
            broadcastAt: broadcastAt, direction: direction, kind: kind, status: status,
            acceptingBlockBlueScore: acceptingBlockBlueScore, isLocallyBroadcast: isLocallyBroadcast,
            reportedAcceptance: reportedAcceptance, acceptanceVerification: acceptanceVerification,
            isCoinbase: true)
    }

    var requiresAcceptanceResolution: Bool {
        acceptingBlockBlueScore == nil || reportedAcceptance == false
    }

    func applyingConfirmationMetadata(from evidence: WalletTransaction) -> WalletTransaction {
        WalletTransaction(id: id, profileID: profileID, transactionID: transactionID,
            destination: destination, amountSompi: amountSompi, feeSompi: feeSompi,
            broadcastAt: broadcastAt, direction: direction, kind: kind,
            status: evidence.status, acceptingBlockBlueScore: evidence.acceptingBlockBlueScore,
            isLocallyBroadcast: isLocallyBroadcast, reportedAcceptance: evidence.reportedAcceptance,
            acceptanceVerification: evidence.acceptanceVerification, isCoinbase: isCoinbase || evidence.isCoinbase)
    }

    func verifyingAcceptance(_ accepted: Bool, at date: Date = Date(), isCoinbase: Bool? = nil) -> WalletTransaction {
        WalletTransaction(id: id, profileID: profileID, transactionID: transactionID,
            destination: destination, amountSompi: amountSompi, feeSompi: feeSompi,
            broadcastAt: broadcastAt, direction: direction, kind: kind,
            status: accepted ? .confirmed : .checking,
            acceptingBlockBlueScore: accepted ? acceptingBlockBlueScore : nil,
            isLocallyBroadcast: isLocallyBroadcast, reportedAcceptance: accepted,
            acceptanceVerification: TransactionAcceptanceVerification(accepted: accepted, checkedAt: date),
            isCoinbase: self.isCoinbase || isCoinbase == true)
    }

    /// Preserve known acceptance through incomplete responses. Only a fresh
    /// verification may invalidate it, or restore it after invalidation.
    func preservingAcceptance(from existing: WalletTransaction) -> WalletTransaction {
        let incoming = preservingLocallyBroadcastInternalTransfer(from: existing)
        if let previous = existing.acceptanceVerification {
            if let next = incoming.acceptanceVerification, next.checkedAt < previous.checkedAt {
                return existing
            }
            if !previous.accepted, incoming.acceptanceVerification == nil {
                return existing
            }
        }
        if let verification = incoming.acceptanceVerification, !verification.accepted {
            // A negative response may have incomplete monetary details. Retain
            // the last known record while invalidating only its acceptance.
            return existing.verifyingAcceptance(false, at: verification.checkedAt, isCoinbase: incoming.isCoinbase)
        }
        let score = incoming.acceptingBlockBlueScore ?? existing.acceptingBlockBlueScore
        let accepted = score != nil || incoming.status == .confirmed || existing.status == .confirmed
        let local = incoming.isLocallyBroadcast || existing.isLocallyBroadcast
        let mergedStatus: WalletTransactionStatus = accepted ? .confirmed
            : (local && (existing.status == .pending || incoming.status == .pending) ? .pending : .checking)
        return WalletTransaction(id: existing.id, profileID: profileID, transactionID: transactionID,
            destination: incoming.destination, amountSompi: incoming.amountSompi,
            feeSompi: incoming.feeSompi, broadcastAt: incoming.broadcastAt,
            direction: incoming.direction, kind: incoming.kind, status: mergedStatus,
            acceptingBlockBlueScore: score, isLocallyBroadcast: local,
            reportedAcceptance: incoming.reportedAcceptance ?? existing.reportedAcceptance,
            acceptanceVerification: incoming.acceptanceVerification ?? existing.acceptanceVerification,
            isCoinbase: incoming.isCoinbase || existing.isCoinbase)
    }

    /// Disk reload restores absent records and fills missing acceptance, but
    /// never replaces newer live amounts, recipients, fees, or timestamps.
    func mergingCachedRecord(_ cached: WalletTransaction) -> WalletTransaction {
        guard acceptanceVerification == nil, acceptingBlockBlueScore == nil,
              cached.acceptanceVerification?.accepted != false,
              cached.acceptingBlockBlueScore != nil || cached.status == .confirmed else { return self }
        return WalletTransaction(id: id, profileID: profileID, transactionID: transactionID,
            destination: destination, amountSompi: amountSompi, feeSompi: feeSompi,
            broadcastAt: broadcastAt, direction: direction, kind: kind, status: .confirmed,
            acceptingBlockBlueScore: cached.acceptingBlockBlueScore,
            isLocallyBroadcast: isLocallyBroadcast || cached.isLocallyBroadcast,
            reportedAcceptance: reportedAcceptance ?? cached.reportedAcceptance,
            acceptanceVerification: cached.acceptanceVerification,
            isCoinbase: isCoinbase || cached.isCoinbase)
    }

    func confirmationCount(currentBlueScore: UInt64?) -> UInt64? {
        guard let acceptingBlockBlueScore,
              let currentBlueScore else {
            return nil
        }
        guard currentBlueScore >= acceptingBlockBlueScore else { return 0 }
        return currentBlueScore - acceptingBlockBlueScore
    }

    func confirmationPresentation(
        currentBlueScore: UInt64?
    ) -> WalletConfirmationPresentation {
        if isCoinbase, acceptanceVerification?.accepted == false { return .notAccepted }
        guard let count = confirmationCount(currentBlueScore: currentBlueScore) else {
            return .checking
        }
        return count >= Self.confirmationThreshold ? .confirmed : .count(count)
    }

    func needsConfirmationUpdates(currentBlueScore: UInt64?) -> Bool {
        guard acceptingBlockBlueScore != nil else { return false }
        guard let count = confirmationCount(currentBlueScore: currentBlueScore) else {
            return true
        }
        return count < Self.confirmationThreshold
    }
}

enum SendSessionStage: String, Equatable {
    case draft
    case verified
    case signing
    case signed
}

struct PlannedChangeOutput: Identifiable, Codable, Equatable, Hashable {
    let addressIndex: Int
    let address: String
    var amountSompi: UInt64

    var id: String {
        address
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private enum CodingKeys: String, CodingKey {
        case addressIndex = "address_index"
        case address
        case amountSompi = "amount_sompi"
    }
}

enum ChangeOutputPlanningError: LocalizedError, Equatable {
    case noOutputs
    case tooManyOutputs
    case duplicateAddress
    case invalidMinimumAmount
    case insufficientChange
    case secureRandomFailure(OSStatus)

    var errorDescription: String? {
        switch self {
        case .noOutputs:
            return "Select at least one change address."
        case .tooManyOutputs:
            return "Select no more than four change addresses."
        case .duplicateAddress:
            return "Each change address may be selected only once."
        case .invalidMinimumAmount:
            return "The minimum change-output amount is invalid."
        case .insufficientChange:
            return "The available change cannot fund every selected output."
        case .secureRandomFailure:
            return "Secure change splitting is unavailable. Try again."
        }
    }
}

enum ChangeOutputPlanner {
    static let maximumOutputCount = 4

    static func autoSplit(
        availableChangeSompi: UInt64,
        selectedOutputs: [PlannedChangeOutput],
        minimumOutputSompi: UInt64
    ) throws -> [PlannedChangeOutput] {
        guard !selectedOutputs.isEmpty else {
            throw ChangeOutputPlanningError.noOutputs
        }
        guard selectedOutputs.count <= maximumOutputCount else {
            throw ChangeOutputPlanningError.tooManyOutputs
        }
        guard minimumOutputSompi > 0 else {
            throw ChangeOutputPlanningError.invalidMinimumAmount
        }
        guard Set(selectedOutputs.map(\.id)).count == selectedOutputs.count else {
            throw ChangeOutputPlanningError.duplicateAddress
        }

        let reserved = minimumOutputSompi.multipliedReportingOverflow(
            by: UInt64(selectedOutputs.count)
        )
        guard !reserved.overflow,
              availableChangeSompi >= reserved.partialValue
        else {
            throw ChangeOutputPlanningError.insufficientChange
        }

        var result = selectedOutputs
        try secureShuffle(&result)

        if result.count == 1 {
            result[0].amountSompi = availableChangeSompi
            return result
        }

        let outputCount = UInt64(result.count)
        let average = availableChangeSompi / outputCount
        let lowerBound = max(minimumOutputSompi, average - average / 4)
        let upperBase = average.addingReportingOverflow(average / 4)
        guard !upperBase.overflow else {
            throw ChangeOutputPlanningError.insufficientChange
        }
        let upperBound = upperBase.partialValue
            + (average % 4 == 0 ? 0 : 1)

        var remaining = availableChangeSompi
        for index in result.indices.dropLast() {
            let remainingCount = UInt64(result.count - index - 1)
            let maximumForRemaining = upperBound.multipliedReportingOverflow(
                by: remainingCount
            )
            let minimumForRemaining = lowerBound.multipliedReportingOverflow(
                by: remainingCount
            )
            guard !maximumForRemaining.overflow,
                  !minimumForRemaining.overflow,
                  remaining >= minimumForRemaining.partialValue
            else {
                throw ChangeOutputPlanningError.insufficientChange
            }

            let feasibleMinimum = max(
                lowerBound,
                remaining > maximumForRemaining.partialValue
                    ? remaining - maximumForRemaining.partialValue
                    : 0
            )
            let feasibleMaximum = min(
                upperBound,
                remaining - minimumForRemaining.partialValue
            )
            guard feasibleMinimum <= feasibleMaximum else {
                throw ChangeOutputPlanningError.insufficientChange
            }

            let range = feasibleMaximum - feasibleMinimum + 1
            let share = feasibleMinimum + (try secureRandom(upperBound: range))
            result[index].amountSompi = share
            remaining -= share
        }

        guard let finalIndex = result.indices.last,
              remaining >= lowerBound,
              remaining <= upperBound
        else {
            throw ChangeOutputPlanningError.insufficientChange
        }
        result[finalIndex].amountSompi = remaining

        let verifiedTotal = result.reduce(into: UInt64?.some(0)) { total, output in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(output.amountSompi)
            total = addition.overflow ? nil : addition.partialValue
        }
        guard verifiedTotal == availableChangeSompi else {
            throw ChangeOutputPlanningError.insufficientChange
        }

        return result
    }

    private static func secureRandom(upperBound: UInt64) throws -> UInt64 {
        guard upperBound > 0 else {
            throw ChangeOutputPlanningError.insufficientChange
        }

        let rejectionThreshold = (0 &- upperBound) % upperBound
        while true {
            var value: UInt64 = 0
            let status = withUnsafeMutableBytes(of: &value) { bytes in
                SecRandomCopyBytes(
                    kSecRandomDefault,
                    bytes.count,
                    bytes.baseAddress!
                )
            }
            guard status == errSecSuccess else {
                throw ChangeOutputPlanningError.secureRandomFailure(status)
            }
            if value >= rejectionThreshold {
                return value % upperBound
            }
        }
    }

    private static func secureShuffle<T>(_ values: inout [T]) throws {
        guard values.count > 1 else { return }
        for upperIndex in stride(from: values.count - 1, through: 1, by: -1) {
            let selectedIndex = Int(
                try secureRandom(upperBound: UInt64(upperIndex + 1))
            )
            values.swapAt(upperIndex, selectedIndex)
        }
    }
}

struct SendSession: Identifiable, Equatable {
    let id: UUID
    let profileID: UUID
    let transactionType: SendTransactionType
    var selectedUTXOs: [WalletUTXO]
    var changeOutputs: [PlannedChangeOutput]
    var usesManualChangeAllocation: Bool
    var recipients: [SendRecipientDraft]
    var destination: String
    var amountText: String
    var sendMax: Bool
    var feeChoice: String
    var customFeeText: String
    var amountBeforeSendMax: String? = nil
    var labelDraft = SendLabelDraft()
    var unsignedPSKB: String?
    var verifiedDigest: String?
    var stage: SendSessionStage
    let createdAt: Date
    var updatedAt: Date
}

struct SendRecipientDraft: Identifiable, Equatable {
    let id: UUID
    var address: String
    var amountText: String

    init(id: UUID = UUID(), address: String = "", amountText: String = "") {
        self.id = id
        self.address = address
        self.amountText = amountText
    }
}

private final class WalletTransactionCache {
    private let fileManager: FileManager
    private let directoryURL: URL?

    init(fileManager: FileManager = .default, directoryURL: URL? = nil) {
        self.fileManager = fileManager
        self.directoryURL = directoryURL ?? fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first?
            .appending(path: "KasSigner", directoryHint: .isDirectory)
            .appending(path: "TransactionHistory", directoryHint: .isDirectory)
    }

    func load(profileID: UUID) -> [WalletTransaction]? {
        guard let fileURL = fileURL(profileID: profileID),
              let data = try? Data(contentsOf: fileURL),
              let transactions = try? JSONDecoder().decode(
                  [WalletTransaction].self,
                  from: data
              ) else {
            return nil
        }

        let profileTransactions = transactions.filter { $0.profileID == profileID }
        // Rewriting on read upgrades any cache created by an older release to
        // complete file protection and applies the backup exclusion before use.
        guard save(profileTransactions, profileID: profileID) else {
            return nil
        }
        return profileTransactions
    }

    @discardableResult
    func save(_ transactions: [WalletTransaction], profileID: UUID) -> Bool {
        guard let directoryURL,
              let fileURL = fileURL(profileID: profileID),
              let data = try? JSONEncoder().encode(
                  transactions.filter { $0.profileID == profileID }
              ) else {
            return false
        }

        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
            try data.write(
                to: fileURL,
                options: [.atomic, .completeFileProtection]
            )
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: directoryURL.path
            )
            try fileManager.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: fileURL.path
            )
            var directoryValues = URLResourceValues()
            directoryValues.isExcludedFromBackup = true
            var mutableDirectoryURL = directoryURL
            try mutableDirectoryURL.setResourceValues(directoryValues)
            var fileValues = URLResourceValues()
            fileValues.isExcludedFromBackup = true
            var mutableFileURL = fileURL
            try mutableFileURL.setResourceValues(fileValues)
            guard try Data(contentsOf: fileURL) == data else { return false }
            return true
        } catch {
            return false
        }
    }

    func remove(profileID: UUID) {
        guard let fileURL = fileURL(profileID: profileID) else { return }
        try? fileManager.removeItem(at: fileURL)
    }

    private func fileURL(profileID: UUID) -> URL? {
        directoryURL?.appending(
            path: profileID.uuidString.lowercased() + ".json",
            directoryHint: .notDirectory
        )
    }
}

/// Move visible accounts only within their existing slots in the saved list.
enum WalletAccountOrdering {
    static func reordered(_ profiles: [WalletProfile], visibleIDs: Set<UUID>,
                          from source: IndexSet, to destination: Int) -> [WalletProfile]? {
        let slots = profiles.indices.filter { visibleIDs.contains(profiles[$0].id) }
        guard (0...slots.count).contains(destination),
              source.allSatisfy({ slots.indices.contains($0) }) else { return nil }
        let visible = slots.map { profiles[$0] }
        let moving = source.map { visible[$0] }
        var remaining = visible.enumerated().filter { !source.contains($0.offset) }.map(\.element)
        let insertion = destination - source.filter { $0 < destination }.count
        remaining.insert(contentsOf: moving, at: insertion)
        var result = profiles
        for (slot, profile) in zip(slots, remaining) { result[slot] = profile }
        return result
    }
}

@MainActor
final class WalletStore: ObservableObject {
    @Published private(set) var activeNetwork: KaspaNetwork = .mainnet
    @Published private(set) var profiles: [WalletProfile] = []
    @Published private(set) var transactions: [WalletTransaction] = []
    @Published private(set) var pendingTransactions: [WalletTransaction] = []
    @Published private(set) var sendSessions: [SendSession] = []
    @Published private(set) var transactionPersistenceErrors: [UUID: String] = [:]
    @Published private(set) var transactionRevision: UInt64 = 0
    @Published var walletStorageAlert: String?
    private var walletStateLoadFailed = false
    @Published var selectedProfileID: UUID? {
        didSet {
            guard !isLoading else { return }
            guard selectedProfileID != pendingImportedProfile?.id else { return }
            if let selectedProfileID,
               profiles.contains(where: { $0.id == selectedProfileID && $0.network == activeNetwork.rawValue }) {
                defaults.set(selectedProfileID.uuidString, forKey: selectionKey(for: activeNetwork))
            }
            save()
        }
    }

    @Published private(set) var pendingImportedProfile: WalletProfile?
    @Published private(set) var accountDeletionRecoveryMessage: String?
    @Published private(set) var pendingAccountDeletionIDs: Set<UUID> = []
    private var selectionBeforePendingImport: UUID?

    private let storageKey = "kassigner.walletProfiles.v1"
    private let transactionsStorageKey = "kassigner.walletTransactions.v1"
    private let selectionKey = "kassigner.selectedWalletProfile.v1"
    private let sendSessionsKey = "kassigner.sendSessions.v1"
    private let receiveIndexKeyPrefix = "kassigner.lastViewedReceiveIndex.v1."
    private let changeIndexKeyPrefix = "kassigner.lastViewedChangeIndex.v1."
    private let usedChangeAddressesKeyPrefix = "kassigner.usedChangeAddresses.v1."
    private let usedReceiveAddressesKeyPrefix = "kassigner.usedReceiveAddresses.v1."
    private let protectedStorage: ProtectedWalletStorage
    private let defaults: UserDefaults
    private let transactionCache: WalletTransactionCache
    private let removeTestnetSeed: (UUID) throws -> Void
    private var persistentState = WalletPersistentState()
    private var isLoading = true

    init(
        protectedStorage: ProtectedWalletStorage = .shared,
        defaults: UserDefaults = .standard,
        transactionCacheDirectoryURL: URL? = nil,
        removeTestnetSeed: @escaping (UUID) throws -> Void = { profileID in
            try TestnetSeedStore.remove(for: profileID)
            try TestnetSeedStore.verifyAbsent(for: profileID)
        }
    ) {
        self.protectedStorage = protectedStorage
        self.defaults = defaults
        transactionCache = WalletTransactionCache(
            directoryURL: transactionCacheDirectoryURL
        )
        self.removeTestnetSeed = removeTestnetSeed
        load()
        do {
            pendingAccountDeletionIDs = Set(try loadDeletionIntents().map(\.profileID))
        } catch {
            accountDeletionRecoveryMessage = "An account deletion recovery record could not be read. Account cleanup is paused; contact support before importing or deleting this account again."
        }
        isLoading = false
    }

    var selectedProfile: WalletProfile? {
        if selectedProfileID == pendingImportedProfile?.id,
           pendingImportedProfile?.network == activeNetwork.rawValue {
            return pendingImportedProfile
        }
        guard let selectedProfileID else { return activeProfiles.first }
        return activeProfiles.first(where: { $0.id == selectedProfileID }) ?? activeProfiles.first
    }

    var activeProfiles: [WalletProfile] {
        profiles.filter {
            $0.network == activeNetwork.rawValue
                && !pendingAccountDeletionIDs.contains($0.id)
        }
    }

    /// Earlier releases did not rebuild Testnet history. Upgrade their profiles
    /// once, preserving public identity, labels, preferences, and existing cache.
    @discardableResult
    func prepareTestnetHistoryUpgrade() -> Bool {
        guard !walletStateLoadFailed else { return false }
        let key = "kassigner.testnetHistoryUpgrade.v1"
        guard !defaults.bool(forKey: key) else { return true }
        let previous = profiles
        let previousState = persistentState
        for index in profiles.indices where profiles[index].network == "testnet-10" {
            profiles[index].requiresInitialHistorySync = true
            if profiles[index].lastHistoricalDiscoveryAt == nil {
                profiles[index].requiresInitialDiscovery = true
            }
        }
        if profiles != previous, !save() {
            profiles = previous
            persistentState = previousState
            return false
        }
        defaults.set(true, forKey: key)
        return true
    }

    func activateNetwork(_ network: KaspaNetwork) {
        guard activeNetwork != network else { return }
        activeNetwork = network
        let storedID = defaults.string(forKey: selectionKey(for: network)).flatMap(UUID.init(uuidString:))
        selectedProfileID = activeProfiles.first(where: { $0.id == storedID })?.id
            ?? activeProfiles.first?.id
    }

    private func selectionKey(for network: KaspaNetwork) -> String {
        "kassigner.selectedWalletProfile.\(network.rawValue).v1"
    }

    func beginPendingImport(_ profile: WalletProfile) {
        guard !walletStateLoadFailed else { return }
        selectionBeforePendingImport = selectedProfileID
        pendingImportedProfile = profile
        selectedProfileID = profile.id
    }

    @discardableResult
    func commitPendingImport(_ profile: WalletProfile) -> Bool {
        guard pendingImportedProfile?.id == profile.id else { return false }
        let previousProfiles = profiles
        let previousSelectedID = selectedProfileID
        let previousState = persistentState
        profiles.append(profile)
        selectedProfileID = profile.id
        guard save() else {
            profiles = previousProfiles
            selectedProfileID = previousSelectedID
            persistentState = previousState
            return false
        }
        pendingImportedProfile = nil
        selectionBeforePendingImport = nil
        return true
    }

    func discardPendingImport() {
        guard pendingImportedProfile != nil else { return }
        pendingImportedProfile = nil
        selectedProfileID = selectionBeforePendingImport
        selectionBeforePendingImport = nil
    }

    @discardableResult
    func add(_ profile: WalletProfile) -> Bool {
        guard !walletStateLoadFailed else { return false }
        let previousSelectedID = selectedProfileID
        let previousState = persistentState
        profiles.append(profile)
        selectedProfileID = profile.id
        guard save() else {
            profiles.removeAll { $0.id == profile.id }
            selectedProfileID = previousSelectedID
            persistentState = previousState
            return false
        }
        return true
    }

    @discardableResult
    func update(_ profile: WalletProfile, completingTestnetVaultRecovery: Bool = false) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return false }
        let previousProfile = profiles[index]
        let previousState = persistentState
        var updated = profile
        // Balance/address refreshes may finish with an older profile snapshot.
        // Only the import coordinator may complete its recovery checkpoint.
        updated.requiresTestnetVaultRecovery = completingTestnetVaultRecovery
            ? false : previousProfile.requiresTestnetVaultRecovery
        profiles[index] = updated
        guard save() else {
            profiles[index] = previousProfile
            persistentState = previousState
            return false
        }
        return true
    }

    @discardableResult
    func moveProfiles(from source: IndexSet, to destination: Int, network: KaspaNetwork) -> Bool {
        guard network == activeNetwork,
              let reordered = WalletAccountOrdering.reordered(profiles,
                  visibleIDs: Set(activeProfiles.map(\.id)), from: source, to: destination) else { return false }
        guard reordered != profiles else { return true }
        let previousProfiles = profiles
        let previousState = persistentState
        profiles = reordered
        guard save() else {
            profiles = previousProfiles
            persistentState = previousState
            return false
        }
        return true
    }

    @discardableResult
    func beginSendSession(
        profileID: UUID,
        selectedUTXOs: [WalletUTXO],
        transactionType: SendTransactionType = .standard
    ) -> SendSession? {
        guard !selectedUTXOs.isEmpty,
              let profile = profiles.first(where: { $0.id == profileID })
        else { return nil }

        let initialChangeCount: Int
        switch transactionType {
        case .standard:
            initialChangeCount = 1
        case .privacyFocused:
            initialChangeCount = 2
        case .decoy:
            initialChangeCount = 4
        }
        let initialIndices = profile.nextChangeIndex..<(profile.nextChangeIndex + initialChangeCount)
        guard initialIndices.allSatisfy(profile.changeAddresses.indices.contains) else {
            return nil
        }

        let now = Date()
        let session = SendSession(
            id: UUID(),
            profileID: profileID,
            transactionType: transactionType,
            selectedUTXOs: selectedUTXOs,
            changeOutputs: initialIndices.map { index in
                PlannedChangeOutput(
                    addressIndex: index,
                    address: profile.changeAddresses[index],
                    amountSompi: 0
                )
            },
            usesManualChangeAllocation: false,
            recipients: [SendRecipientDraft()],
            destination: "",
            amountText: "",
            sendMax: false,
            feeChoice: "normal",
            customFeeText: "",
            unsignedPSKB: nil,
            verifiedDigest: nil,
            stage: .draft,
            createdAt: now,
            updatedAt: now
        )
        sendSessions.removeAll { $0.profileID == profileID }
        sendSessions.append(session)
        return session
    }

    func sendSession(profileID: UUID) -> SendSession? {
        sendSessions.first { $0.profileID == profileID }
    }

    func sendSession(id: UUID, profileID: UUID) -> SendSession? {
        sendSessions.first { $0.id == id && $0.profileID == profileID }
    }

    func updateSendSession(_ session: SendSession) {
        guard profiles.contains(where: { $0.id == session.profileID }),
              sendSessions.contains(where: {
                  $0.id == session.id && $0.profileID == session.profileID
              }) else { return }
        var updated = session
        updated.updatedAt = Date()
        replaceSendSession(updated)
    }

    func cancelSendSession(profileID: UUID) {
        sendSessions.removeAll { $0.profileID == profileID }
    }

    func cancelSendSession(id: UUID, profileID: UUID) {
        sendSessions.removeAll { $0.id == id && $0.profileID == profileID }
    }

    @discardableResult
    func reserveChangeAddress(profileID: UUID, index: Int) -> Bool {
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }),
              index == profiles[profileIndex].nextChangeIndex
        else {
            return false
        }

        profiles[profileIndex].nextChangeIndex = index + 1
        save()
        return true
    }

    @discardableResult
    func recordSelectedChangeAddress(profileID: UUID, index: Int) -> Bool {
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }),
              profiles[profileIndex].changeAddresses.indices.contains(index) else { return false }
        if index >= profiles[profileIndex].nextChangeIndex {
            profiles[profileIndex].nextChangeIndex = index + 1
            save()
        }
        return true
    }

    @discardableResult
    func reserveReceiveAddress(profileID: UUID, index: Int) -> Bool {
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }),
              index == profiles[profileIndex].nextReceiveIndex
        else {
            return false
        }

        profiles[profileIndex].nextReceiveIndex = index + 1
        save()
        return true
    }

    @discardableResult
    func recordSelectedReceiveAddress(profileID: UUID, index: Int) -> Bool {
        guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }),
              profiles[profileIndex].receiveAddresses.indices.contains(index) else { return false }
        if index >= profiles[profileIndex].nextReceiveIndex {
            profiles[profileIndex].nextReceiveIndex = index + 1
            save()
        }
        return true
    }

    func lastViewedReceiveIndex(for profileID: UUID, addressCount: Int) -> Int {
        guard addressCount > 0 else { return 0 }
        let stored = persistentState.receiveIndices[profileID.uuidString] ?? 0
        return min(max(0, stored), addressCount - 1)
    }

    func setLastViewedReceiveIndex(_ index: Int, for profileID: UUID, addressCount: Int) {
        guard addressCount > 0 else { return }
        let clamped = min(max(0, index), addressCount - 1)
        persistentState.receiveIndices[profileID.uuidString] = clamped
        persistProtectedState()
    }

    func lastViewedChangeIndex(for profileID: UUID, addressCount: Int) -> Int {
        guard addressCount > 0 else { return 0 }
        let stored = persistentState.changeIndices[profileID.uuidString] ?? 0
        return min(max(0, stored), addressCount - 1)
    }

    func setLastViewedChangeIndex(_ index: Int, for profileID: UUID, addressCount: Int) {
        guard addressCount > 0 else { return }
        let clamped = min(max(0, index), addressCount - 1)
        persistentState.changeIndices[profileID.uuidString] = clamped
        persistProtectedState()
    }

    func isChangeAddressLocallyUsed(_ address: String, profileID: UUID) -> Bool {
        locallyUsedChangeAddresses(for: profileID).contains(
            normalizedWalletAddress(address)
        )
    }

    func isReceiveAddressLocallyUsed(_ address: String, profileID: UUID) -> Bool {
        locallyUsedReceiveAddresses(for: profileID).contains(
            normalizedWalletAddress(address)
        )
    }

    @discardableResult
    func recordBroadcastedTransaction(
        profileID: UUID,
        transactionID: String,
        destination: String,
        amountSompi: UInt64,
        feeSompi: UInt64,
        committedChangeIndices: [Int] = []
    ) -> Bool {
        let normalizedTransactionID = transactionID
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !normalizedTransactionID.isEmpty else { return false }

        if !committedChangeIndices.isEmpty {
            guard let profileIndex = profiles.firstIndex(where: { $0.id == profileID }),
                  Set(committedChangeIndices).count == committedChangeIndices.count,
                  committedChangeIndices.allSatisfy(
                    profiles[profileIndex].changeAddresses.indices.contains
                  )
            else {
                return false
            }

            for committedChangeIndex in committedChangeIndices {
                markChangeAddressLocallyUsed(
                    profiles[profileIndex].changeAddresses[committedChangeIndex],
                    profileID: profileID
                )
            }

            guard let highestCommittedIndex = committedChangeIndices.max() else {
                return false
            }
            profiles[profileIndex].nextChangeIndex = max(
                profiles[profileIndex].nextChangeIndex,
                highestCommittedIndex + 1
            )
        }
        sendSessions.removeAll { $0.profileID == profileID }

        let normalizedDestination = destination
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let profile = profiles.first(where: { $0.id == profileID })
        if profile?.receiveAddresses.contains(where: {
            normalizedWalletAddress($0) == normalizedDestination
        }) == true {
            markReceiveAddressLocallyUsed(
                normalizedDestination,
                profileID: profileID
            )
        }
        let knownWalletAddresses = Set(
            ((profile?.receiveAddresses ?? []) + (profile?.changeAddresses ?? []))
                .map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                }
        )
        let isInternalTransfer = knownWalletAddresses.contains(normalizedDestination)

        let pendingTransaction = WalletTransaction(
            profileID: profileID,
            transactionID: normalizedTransactionID,
            destination: isInternalTransfer ? "Internal Transfer" : destination,
            amountSompi: amountSompi,
            feeSompi: feeSompi,
            broadcastAt: Date(),
            direction: .sent,
            kind: isInternalTransfer ? .internalTransfer : .sent,
            status: .pending,
            isLocallyBroadcast: true
        )

        // Repeated broadcast callbacks cannot reset already accepted records.
        if let existing = transactions.first(where: { $0.profileID == profileID && $0.transactionID.lowercased() == normalizedTransactionID }),
           existing.acceptingBlockBlueScore != nil || existing.status == .confirmed { return true }
        var updatedPending = pendingTransactions
        if let existingIndex = updatedPending.firstIndex(where: {
            $0.profileID == profileID
                && $0.transactionID.caseInsensitiveCompare(normalizedTransactionID) == .orderedSame
        }) {
            updatedPending[existingIndex] = pendingTransaction.preservingID(
                updatedPending[existingIndex].id
            )
        } else {
            updatedPending.append(pendingTransaction)
        }

        pendingTransactions = updatedPending
        rebuildPublishedTransactions()
        transactionRevision &+= 1
        save()
        return true
    }

    func recordObservedUTXOTransactions(
        profileID: UUID,
        addedUTXOs: [WalletUTXO]
    ) {
        let pendingIDs = Set(pendingTransactions.filter { $0.profileID == profileID }
            .map { $0.transactionID.lowercased() })
        let existingIDs = Set(transactions.filter { $0.profileID == profileID }
            .map { $0.transactionID.lowercased() })
        let grouped = Dictionary(grouping: addedUTXOs) { $0.txID.lowercased() }
        var additions: [WalletTransaction] = []

        for (transactionID, utxos) in grouped {
            guard !transactionID.isEmpty,
                  !pendingIDs.contains(transactionID),
                  !existingIDs.contains(transactionID) else { continue }

            additions.append(
                WalletTransaction(
                    profileID: profileID,
                    transactionID: transactionID,
                    destination: "Multiple senders",
                    amountSompi: utxos.reduce(UInt64(0)) { $0 &+ $1.amount },
                    feeSompi: 0,
                    broadcastAt: Date(),
                    direction: .received,
                    // The UTXO proves network activity, not the accepting score.
                    status: .checking
                )
            )
        }

        guard !additions.isEmpty else { return }
        transactions = transactions + additions
        pendingTransactions.append(contentsOf: additions)
        transactionRevision &+= 1
        save()
    }

    @discardableResult
    func mergeSyncedTransactions(
        _ syncedTransactions: [WalletTransaction],
        profileID: UUID
    ) -> Bool {
        let existingForProfile = transactions.filter { $0.profileID == profileID }
        let existingByID = Dictionary(
            existingForProfile.map { ($0.transactionID.lowercased(), $0) },
            uniquingKeysWith: { current, _ in current }
        )
        let syncedIDs = Set(syncedTransactions.map { $0.transactionID.lowercased() })
        let confirmed = syncedTransactions.map { transaction in
            guard let existing = existingByID[transaction.transactionID.lowercased()] else {
                return transaction
            }
            return transaction.preservingAcceptance(from: existing)
        }
        let pending = pendingTransactions.filter {
            $0.profileID == profileID
                && !syncedIDs.contains($0.transactionID.lowercased())
        }
        pendingTransactions.removeAll { $0.profileID == profileID }
        let retainedExisting = existingForProfile.filter {
            !syncedIDs.contains($0.transactionID.lowercased())
        }

        transactions = transactions.filter { $0.profileID != profileID }
            + confirmed
            + pending
            + retainedExisting.filter { retained in
                !pending.contains { $0.transactionID.caseInsensitiveCompare(retained.transactionID) == .orderedSame }
            }
        pendingTransactions += transactions.filter { $0.profileID == profileID && $0.requiresAcceptanceResolution }
        transactionRevision &+= 1
        return persistTransactionHistory(profileID: profileID)
    }

    @discardableResult
    func completeInitialHistorySync(profileID: UUID) -> Bool {
        guard let index = profiles.firstIndex(where: { $0.id == profileID }) else { return false }
        guard profiles[index].requiresInitialHistorySync else { return true }
        profiles[index].requiresInitialHistorySync = false
        guard persistProtectedState() else {
            profiles[index].requiresInitialHistorySync = true
            persistentState.profiles = profiles
            return false
        }
        return true
    }

    /// Immutable identity upgrade for an existing account history. One linear
    /// update and one save avoid rewriting a mining archive for every API batch.
    @discardableResult
    func identifyCoinbaseTransactions(_ ids: Set<String>, profileID: UUID) -> Bool {
        guard !ids.isEmpty else { return true }
        var changed = false
        transactions = transactions.map { transaction in
            guard transaction.profileID == profileID, !transaction.isCoinbase,
                  ids.contains(transaction.transactionID.lowercased()) else { return transaction }
            changed = true
            return transaction.identifyingCoinbase()
        }
        guard changed else { return true }
        pendingTransactions = pendingTransactions.map { transaction in
            guard transaction.profileID == profileID, !transaction.isCoinbase,
                  ids.contains(transaction.transactionID.lowercased()) else { return transaction }
            return transaction.identifyingCoinbase()
        }
        transactionRevision &+= 1
        return persistTransactionHistory(profileID: profileID)
    }

    @discardableResult
    func mergeResolvedTransactions(
        _ resolvedTransactions: [WalletTransaction],
        profileID: UUID,
        acceptanceInvalidationBaselines: [String: WalletTransaction] = [:],
        confirmationMetadataOnly: Bool = false
    ) -> Bool {
        guard !resolvedTransactions.isEmpty else { return true }
        var updated = transactions

        for transaction in resolvedTransactions where transaction.profileID == profileID {
            if transaction.acceptanceVerification?.accepted == false,
               let baseline = acceptanceInvalidationBaselines[transaction.transactionID.lowercased()] {
                // Acceptance may have changed while verification was awaiting
                // the network. Never revoke a newer live record using that result.
                guard updated.first(where: { $0.profileID == profileID && $0.transactionID.lowercased() == transaction.transactionID.lowercased() }) == baseline else { continue }
            }
            if let index = updated.firstIndex(where: {
                $0.profileID == profileID
                    && $0.transactionID.caseInsensitiveCompare(transaction.transactionID) == .orderedSame
            }) {
                let existing = updated[index]
                let incoming = confirmationMetadataOnly ? existing.applyingConfirmationMetadata(from: transaction) : transaction
                updated[index] = incoming.preservingAcceptance(from: existing)
            } else if !confirmationMetadataOnly {
                updated.append(transaction)
            }
        }

        pendingTransactions.removeAll { $0.profileID == profileID }
        pendingTransactions += updated.filter { $0.profileID == profileID && $0.requiresAcceptanceResolution }
        transactions = updated
        transactionRevision &+= 1
        return persistTransactionHistory(profileID: profileID)
    }

    func reloadCachedTransactions(profileID: UUID) {
        guard let cached = transactionCache.load(profileID: profileID) else {
            if transactionPersistenceErrors[profileID] != nil { _ = persistTransactionHistory(profileID: profileID) }
            return
        }
        let current = transactions.filter { $0.profileID == profileID }
        let byID = Dictionary(current.map { ($0.transactionID.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let cachedIDs = Set(cached.map { $0.transactionID.lowercased() })
        let merged = cached.map { row in
            byID[row.transactionID.lowercased()].map { $0.mergingCachedRecord(row) } ?? row
        } + current.filter { !cachedIDs.contains($0.transactionID.lowercased()) }
        transactions = transactions.filter { $0.profileID != profileID } + merged
        pendingTransactions = pendingTransactions.filter { $0.profileID != profileID }
            + merged.filter { $0.requiresAcceptanceResolution }
        transactionRevision &+= 1
        if merged != cached { _ = persistTransactionHistory(profileID: profileID) }
    }

    @discardableResult
    func remove(at offsets: IndexSet) -> Bool {
        let previousProfiles = profiles
        let previousSelectedID = selectedProfileID
        let previousState = persistentState
        let removedProfileIDs = offsets.compactMap { index in
            profiles.indices.contains(index) ? profiles[index].id : nil
        }

        for profileID in removedProfileIDs {
            let key = profileID.uuidString
            persistentState.receiveIndices.removeValue(forKey: key)
            persistentState.changeIndices.removeValue(forKey: key)
            persistentState.usedChangeAddresses.removeValue(forKey: key)
            persistentState.usedReceiveAddresses.removeValue(forKey: key)
        }

        profiles.remove(atOffsets: offsets)
        if let selectedProfileID, !profiles.contains(where: { $0.id == selectedProfileID }) {
            self.selectedProfileID = profiles.first?.id
        }
        guard persistProtectedState() else {
            profiles = previousProfiles
            selectedProfileID = previousSelectedID
            persistentState = previousState
            return false
        }
        for profileID in removedProfileIDs {
            transactionCache.remove(profileID: profileID)
            TransactionGraphCache.shared.remove(profileID: profileID)
        }
        sendSessions.removeAll { removedProfileIDs.contains($0.profileID) }
        transactions.removeAll { removedProfileIDs.contains($0.profileID) }
        pendingTransactions.removeAll { removedProfileIDs.contains($0.profileID) }
        return true
    }

    @discardableResult
    func deleteAccount(
        profileID: UUID,
        cleanup: (UUID) -> Void = { _ in }
    ) -> WalletDeletionResult {
        guard !walletStateLoadFailed else { return .profilePersistenceFailed }
        guard let profile = profiles.first(where: { $0.id == profileID }) else {
            return .deleted
        }
        var intents: [WalletDeletionIntent]
        do {
            intents = try loadDeletionIntents()
        } catch {
            accountDeletionRecoveryMessage = "Account deletion could not start because its recovery record could not be read. No account data was changed."
            return .journalPersistenceFailed
        }
        if let existingIntent = intents.first(where: { $0.profileID == profileID }) {
            guard existingIntent.network == profile.network else {
                accountDeletionRecoveryMessage = "The account deletion record does not match this account. No further account data was changed."
                return .journalPersistenceFailed
            }
            return finishAccountDeletion(
                existingIntent,
                intents: intents,
                cleanup: cleanup
            )
        }

        let previousIntents = intents
        let intent = WalletDeletionIntent(profileID: profileID, network: profile.network)
        intents.append(intent)
        guard saveDeletionIntents(intents) else {
            // Preserve earlier pending deletions. A failed read-after-write
            // can still leave the new intent on disk, so restore the prior
            // journal and verify that restoration before changing the account.
            if !saveDeletionIntents(previousIntents) {
                if let persistedIntents = try? loadDeletionIntents() {
                    pendingAccountDeletionIDs = Set(persistedIntents.map(\.profileID))
                }
                accountDeletionRecoveryMessage = "The deletion record could not be verified or cleared. Account deletion may resume when the app is reopened."
            } else {
                accountDeletionRecoveryMessage = "The deletion record could not be saved. The account and its recovery words were left unchanged."
            }
            return .journalPersistenceFailed
        }
        return finishAccountDeletion(intent, intents: intents, cleanup: cleanup)
    }

    @discardableResult
    func resumePendingAccountDeletions(
        cleanup: (UUID) -> Void = { _ in }
    ) -> Bool {
        guard !walletStateLoadFailed else { return false }
        let intents: [WalletDeletionIntent]
        do {
            intents = try loadDeletionIntents()
        } catch {
            accountDeletionRecoveryMessage = "An account deletion recovery record could not be read. Account cleanup is paused; contact support before importing or deleting this account again."
            return false
        }
        guard !intents.isEmpty else {
            pendingAccountDeletionIDs = []
            accountDeletionRecoveryMessage = nil
            return true
        }
        for intent in intents {
            let currentIntents: [WalletDeletionIntent]
            do {
                currentIntents = try loadDeletionIntents()
            } catch {
                accountDeletionRecoveryMessage = "An account deletion recovery record could not be read. Account cleanup is paused; contact support before importing or deleting this account again."
                return false
            }
            guard finishAccountDeletion(intent, intents: currentIntents, cleanup: cleanup) == .deleted else {
                return false
            }
        }
        accountDeletionRecoveryMessage = nil
        return true
    }

    private static let deletionJournalFileName = "wallet-deletion-intents.json"

    private func loadDeletionIntents() throws -> [WalletDeletionIntent] {
        let intents = try protectedStorage.loadIfPresent(
            [WalletDeletionIntent].self,
            fileName: Self.deletionJournalFileName
        ) ?? []
        guard Set(intents.map(\.profileID)).count == intents.count,
              intents.allSatisfy({
                  $0.network == KaspaNetwork.mainnet.rawValue
                      || $0.network == KaspaNetwork.testnet10.rawValue
              }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return intents
    }

    private func saveDeletionIntents(_ intents: [WalletDeletionIntent]) -> Bool {
        let didSave: Bool
        if intents.isEmpty {
            didSave = protectedStorage.removeAndVerify(fileName: Self.deletionJournalFileName)
        } else {
            didSave = protectedStorage.save(intents, fileName: Self.deletionJournalFileName)
        }
        if didSave {
            pendingAccountDeletionIDs = Set(intents.map(\.profileID))
        }
        return didSave
    }

    private func finishAccountDeletion(
        _ intent: WalletDeletionIntent,
        intents: [WalletDeletionIntent],
        cleanup: (UUID) -> Void
    ) -> WalletDeletionResult {
        if let profile = profiles.first(where: { $0.id == intent.profileID }),
           profile.network != intent.network {
            accountDeletionRecoveryMessage = "The account deletion record does not match this account. No further account data was changed."
            return .journalPersistenceFailed
        }
        // Remove and verify the signer secret before committing profile
        // deletion. The durable intent lets a relaunch finish the profile
        // removal if the app stops between these steps.
        if intent.network == KaspaNetwork.testnet10.rawValue {
            do {
                try removeTestnetSeed(intent.profileID)
            } catch {
                accountDeletionRecoveryMessage = "The account is hidden from active wallets because its Testnet recovery words could not yet be removed from Keychain. Deletion will retry when the app is reopened."
                return .seedCleanupPending
            }
        }

        if let index = profiles.firstIndex(where: { $0.id == intent.profileID }),
           !remove(at: IndexSet(integer: index)) {
            accountDeletionRecoveryMessage = "The Testnet recovery words were removed, but the account profile could not yet be saved as deleted. It is hidden from active wallets while deletion retries."
            return .profilePersistenceFailed
        }

        cleanup(intent.profileID)
        let historyProgress = "history-progress-\(intent.network)-\(intent.profileID.uuidString.lowercased()).json"
        guard protectedStorage.removeAndVerify(fileName: historyProgress) else {
            accountDeletionRecoveryMessage = "History progress could not be removed. Account cleanup will retry when the app is reopened."
            return .journalPersistenceFailed
        }
        let reconciliation = "targeted-reconciliation-\(intent.network)-\(intent.profileID.uuidString.lowercased()).json"
        guard protectedStorage.removeAndVerify(fileName: reconciliation) else {
            accountDeletionRecoveryMessage = "Transaction repair progress could not be removed. Account cleanup will retry when the app is reopened."
            return .journalPersistenceFailed
        }
        let remaining = intents.filter { $0.profileID != intent.profileID }
        guard saveDeletionIntents(remaining) else {
            accountDeletionRecoveryMessage = "Account data was removed, but its deletion record could not be cleared. Cleanup will be verified again when the app is reopened."
            return .journalPersistenceFailed
        }
        accountDeletionRecoveryMessage = nil
        return .deleted
    }

    private func load() {
        do {
            if let protectedState = try protectedStorage.loadIfPresent(
                WalletPersistentState.self,
                fileName: "wallet-state.json"
            ) {
                persistentState = protectedState
            } else {
                persistentState = legacyPersistentState()
                if protectedStorage.save(persistentState, fileName: "wallet-state.json") {
                    removeLegacyWalletState()
                }
            }
        } catch {
            // A failed read is not a first launch. Preserve the original file,
            // legacy state and deletion journal until it can be read safely.
            walletStateLoadFailed = true
            walletStorageAlert = "Account data could not be read. The saved file was left unchanged. Unlock the device and reopen the app. If this continues, do not delete or reinstall the app."
            return
        }

        let incompleteProfiles = persistentState.profiles.filter { $0.requiresInitialDiscovery && $0.network == "mainnet" }
        profiles = persistentState.profiles.filter { !$0.requiresInitialDiscovery || $0.network != "mainnet" }
        let interruptedImport = incompleteProfiles.first {
            $0.id == persistentState.selectedProfileID
        }
        if let interruptedImport {
            // Imports from builds that persisted discovery too early are made
            // transient. A later relaunch falls back to the last completed wallet.
            pendingImportedProfile = interruptedImport
            selectionBeforePendingImport = profiles.first?.id
            selectedProfileID = interruptedImport.id
            persistentState.profiles = profiles
            persistentState.selectedProfileID = selectionBeforePendingImport
            _ = protectedStorage.save(
                persistentState,
                fileName: "wallet-state.json"
            )
        } else if let selectedID = persistentState.selectedProfileID,
           profiles.contains(where: { $0.id == selectedID }) {
            selectedProfileID = selectedID
        } else {
            selectedProfileID = profiles.first?.id
        }

        for incompleteProfile in incompleteProfiles {
            transactionCache.remove(profileID: incompleteProfile.id)
            TransactionGraphCache.shared.remove(profileID: incompleteProfile.id)
        }

        let legacyTransactions: [WalletTransaction]
        if let data = defaults.data(forKey: transactionsStorageKey),
           let decoded = try? JSONDecoder().decode([WalletTransaction].self, from: data) {
            legacyTransactions = decoded
        } else {
            legacyTransactions = []
        }

        var migratedLegacyHistory = false
        transactions = profiles.flatMap { profile in
            if let cached = transactionCache.load(profileID: profile.id) {
                return cached
            }

            let legacyForProfile = legacyTransactions.filter {
                $0.profileID == profile.id
            }
            if !legacyForProfile.isEmpty {
                migratedLegacyHistory = true
            }
            return legacyForProfile
        }
        pendingTransactions = transactions.filter { $0.requiresAcceptanceResolution }

        // Signing drafts are intentionally never restored. Existing persisted
        // drafts are purged during the upgrade to memory-only sessions.
        defaults.removeObject(forKey: sendSessionsKey)
        sendSessions = []

        if migratedLegacyHistory {
            if persistTransactionCache() {
                defaults.removeObject(forKey: transactionsStorageKey)
            }
        }
    }

    @discardableResult
    private func save() -> Bool {
        guard !walletStateLoadFailed else { return false }
        persistentState.profiles = profiles
        persistentState.selectedProfileID = selectedProfileID
        let didSaveWalletState = persistProtectedState()
        if didSaveWalletState {
            _ = persistTransactionCache()
        }
        return didSaveWalletState
    }

    private func replaceSendSession(_ session: SendSession) {
        sendSessions.removeAll { $0.profileID == session.profileID }
        sendSessions.append(session)
    }

    private func locallyUsedChangeAddresses(for profileID: UUID) -> Set<String> {
        Set(persistentState.usedChangeAddresses[profileID.uuidString] ?? [])
    }

    private func markChangeAddressLocallyUsed(_ address: String, profileID: UUID) {
        var addresses = locallyUsedChangeAddresses(for: profileID)
        addresses.insert(normalizedWalletAddress(address))
        persistentState.usedChangeAddresses[profileID.uuidString] = addresses.sorted()
        persistProtectedState()
    }

    private func locallyUsedReceiveAddresses(for profileID: UUID) -> Set<String> {
        Set(persistentState.usedReceiveAddresses[profileID.uuidString] ?? [])
    }

    private func markReceiveAddressLocallyUsed(_ address: String, profileID: UUID) {
        var addresses = locallyUsedReceiveAddresses(for: profileID)
        addresses.insert(normalizedWalletAddress(address))
        persistentState.usedReceiveAddresses[profileID.uuidString] = addresses.sorted()
        persistProtectedState()
    }

    private func normalizedWalletAddress(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    @discardableResult
    private func persistTransactionCache() -> Bool {
        guard !profiles.isEmpty || transactions.isEmpty else { return false }
        var succeeded = true
        for profile in profiles {
            if !persistTransactionHistory(profileID: profile.id) { succeeded = false }
        }
        return succeeded
    }

    private func persistTransactionHistory(profileID: UUID) -> Bool {
        let saved = transactionCache.save(transactions.filter { $0.profileID == profileID }, profileID: profileID)
        transactionPersistenceErrors[profileID] = saved ? nil
            : "Updated transaction confirmations could not be saved on this device. Free up storage or unlock the device, then refresh to retry."
        return saved
    }

    @discardableResult
    private func persistProtectedState() -> Bool {
        guard !walletStateLoadFailed else { return false }
        persistentState.profiles = profiles
        persistentState.selectedProfileID = selectedProfileID
        return protectedStorage.save(
            persistentState,
            fileName: "wallet-state.json"
        )
    }

    private func legacyPersistentState() -> WalletPersistentState {
        let legacyProfiles: [WalletProfile]
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([WalletProfile].self, from: data) {
            legacyProfiles = decoded
        } else {
            legacyProfiles = []
        }

        let selectedID = defaults.string(forKey: selectionKey)
            .flatMap(UUID.init(uuidString:))
        var state = WalletPersistentState(
            profiles: legacyProfiles,
            selectedProfileID: selectedID
        )
        for profile in legacyProfiles {
            let id = profile.id.uuidString
            state.receiveIndices[id] = defaults.integer(
                forKey: receiveIndexKeyPrefix + id
            )
            state.changeIndices[id] = defaults.integer(
                forKey: changeIndexKeyPrefix + id
            )
            state.usedChangeAddresses[id] = defaults.stringArray(
                forKey: usedChangeAddressesKeyPrefix + id
            ) ?? []
            state.usedReceiveAddresses[id] = defaults.stringArray(
                forKey: usedReceiveAddressesKeyPrefix + id
            ) ?? []
        }
        return state
    }

    private func removeLegacyWalletState() {
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: selectionKey)
        for profile in persistentState.profiles {
            let id = profile.id.uuidString
            defaults.removeObject(forKey: receiveIndexKeyPrefix + id)
            defaults.removeObject(forKey: changeIndexKeyPrefix + id)
            defaults.removeObject(forKey: usedChangeAddressesKeyPrefix + id)
            defaults.removeObject(forKey: usedReceiveAddressesKeyPrefix + id)
        }
    }

    private func rebuildPublishedTransactions() {
        let pendingKeys = Set(pendingTransactions.map {
            "\($0.profileID.uuidString.lowercased()):\($0.transactionID.lowercased())"
        })
        transactions = transactions.filter {
            !pendingKeys.contains(
                "\($0.profileID.uuidString.lowercased()):\($0.transactionID.lowercased())"
            )
        } + pendingTransactions
    }
}
