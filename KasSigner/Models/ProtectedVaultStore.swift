import Foundation
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct ProtectedVaultRecoveryDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct ProtectedVaultRecoveryBackup: Codable {
    let version: Int
    let walletFingerprint: String
    var network: String? = nil
    let vaults: [ProtectedVault]
    let setupDrafts: [ProtectedVaultSetupDraft]
    var timeLockedSetupDrafts: [TimeLockedVaultSetupDraft]? = nil
    var historyBodies: [VaultHistoryBody]? = nil
}

/// Public transaction data only. Body identity is authenticated again by Rust
/// on import/use; this record carries no claim of current chain acceptance.
/// Public signed transaction retained before its first submission. Presence
/// never proves node acceptance; it prevents unsafe draft deletion/replacement.
struct VaultFundingAttempt: Codable, Equatable {
    let transactionID: String
    let signedPSKB: String
    let network: String
    let vaultAddress: String
    let outputIndex: UInt32
    let amountSompi: UInt64
    let feeSompi: UInt64
    let covenantID: String
    var acknowledged = false

    static func merge(_ current: Self?, _ incoming: Self?) throws -> Self? {
        guard let current else { return incoming }
        guard let incoming else { return current }
        var a = current, b = incoming
        a.acknowledged = false; b.acknowledged = false
        guard a == b else { throw VaultRecoveryMerge.conflict() }
        var result = current
        result.acknowledged = current.acknowledged || incoming.acknowledged
        return result
    }
}

@MainActor
struct VaultFundingBroadcastServices {
    let outputs: (String) async throws -> [WalletUTXO]
    let inputs: () async throws -> [WalletUTXO]
    let submit: (String) async throws -> String
}

/// Status-screen retry state; submission still uses the durable journal's verifier.
@MainActor
final class VaultFundingRetryCoordinator: ObservableObject {
    enum Notice: String {
        case failed = "Funding retry failed"
        case recordPending = "Funding submitted; record pending"
    }
    @Published private(set) var isWorking = false
    @Published var notice: Notice?
    private var generation = UUID()

    func cancel() { generation = UUID() }

    func retry(id: UUID, type: VaultArchiveRecordType, profile: WalletProfile, network: KaspaNetwork,
               store: ProtectedVaultStore, engine: KasSignerEngine, node: [String: Any],
               verifyContext: () throws -> Void, authorize: () async -> Bool,
               services: VaultFundingBroadcastServices? = nil,
               onSubmitted: (VaultFundingAttempt, String) async -> Void = { _, _ in }) async {
        guard !isWorking else { return }
        notice = nil
        guard let attempt = store.fundingAttempt(id: id, type: type) else { return }
        isWorking = true
        let token = UUID(); generation = token
        defer { isWorking = false }
        func checkIdentity() throws {
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            try verifyContext()
        }
        func checkAttempt() throws {
            try checkIdentity()
            guard store.fundingAttempt(id: id, type: type) == attempt else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
        }
        do {
            let result = try await TransactionBroadcastAuthorization.run(verifyContext: checkAttempt,
                authorize: authorize, broadcast: {
                    try await store.submitFundingBroadcast(id: id, type: type, profile: profile,
                        network: network, engine: engine, node: node, verifyContext: checkAttempt, services: services)
                })
            guard let result else { return }
            try checkIdentity()
            await onSubmitted(attempt, result)
        } catch is CancellationError {
            // Leaving the status screen must never start a hidden submission.
        } catch {
            if generation == token && !Task.isCancelled { notice = .failed }
        }
    }
}

struct VaultHistoryBody: Codable, Equatable {
    let transactionID: String
    let body: String

    static func merge(_ local: [Self], _ incoming: [Self]) throws -> [Self] {
        var result = local
        for entry in incoming {
            guard ExternalVaultDiscoveryClient.validID(entry.transactionID), entry.body.utf8.count <= 20_000_000 else {
                throw VaultRecoveryMerge.conflict()
            }
            if let previous = result.first(where: { $0.transactionID == entry.transactionID }) {
                guard previous.body == entry.body else { throw VaultRecoveryMerge.conflict() }
            } else { result.append(entry) }
        }
        return result.sorted { $0.transactionID < $1.transactionID }
    }
}

struct VaultRecoveryImportResult: Equatable {
    let protectedVaults: Int
    let timeLockedVaults: Int
    let protectedSetupDrafts: Int
    let timeLockedSetupDrafts: Int
    let recordsInFile: Int
    var updatedRecords: Int = 0

    var totalImported: Int {
        protectedVaults + timeLockedVaults + protectedSetupDrafts + timeLockedSetupDrafts
    }
}

/// A historical observation of one exact consumed output. Invalidated receipts
/// are retained so an older backup cannot silently close a reopened output.
struct VaultSpendReceipt: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case approved, recovery, delayStart, pendingRecovery, delayCompleted, timeClaim }
    let sourceOutpoint: String
    let transactionID: String
    let kind: Kind
    var invalidatedAt: Date? = nil
    var acceptancePending: Bool? = nil
    var isReverted: Bool { invalidatedAt != nil && acceptancePending != true }
    var id: String { "\(sourceOutpoint.lowercased())/\(transactionID.lowercased())" }

    static func merge(_ local: [Self], _ incoming: [Self]) throws -> [Self] {
        var result = local
        for receipt in incoming {
            guard ExternalVaultDiscoveryClient.validID(receipt.transactionID),
                  validOutpoint(receipt.sourceOutpoint) else { throw VaultRecoveryMerge.conflict() }
            if let old = result.first(where: { $0.id == receipt.id }) {
                guard old.kind == receipt.kind else { throw VaultRecoveryMerge.conflict() }
            } else { result.append(receipt) }
        }
        return result
    }
    static func validOutpoint(_ value: String) -> Bool {
        let parts = value.split(separator: ":")
        return parts.count == 2 && ExternalVaultDiscoveryClient.validID(String(parts[0])) && UInt32(parts[1]) != nil
    }
    static func observe(_ receipt: Self, in receipts: inout [Self]) {
        // A fresh node proof supersedes other observations for this source.
        for i in receipts.indices where receipts[i].sourceOutpoint.caseInsensitiveCompare(receipt.sourceOutpoint) == .orderedSame {
            receipts[i].invalidatedAt = .now
        }
        if let i = receipts.firstIndex(where: { $0.id == receipt.id }) { receipts[i] = receipt }
        else { receipts.append(receipt) }
    }
    static func invalidate(source: String, in receipts: inout [Self], at date: Date) {
        for i in receipts.indices where receipts[i].sourceOutpoint.caseInsensitiveCompare(source) == .orderedSame {
            receipts[i].invalidatedAt = date
        }
    }
}

// Recovery files contain historical observations, not proof of current chain state.
// Merge durable descriptors/history; keep local presentation and chain snapshots.
enum VaultRecoveryMerge {
    static func conflict() -> KasSignerEngine.EngineError {
        .javascript("A saved record conflicts with the recovery file. No records were imported.")
    }

    private static func field<T: Equatable>(_ current: T?, _ incoming: T?) throws -> T? {
        if let current, let incoming, current != incoming { throw conflict() }
        return current ?? incoming
    }

    private static func text(_ current: String?, _ incoming: String?) throws -> String? {
        if let current, let incoming,
           current.caseInsensitiveCompare(incoming) != .orderedSame { throw conflict() }
        return current ?? incoming
    }

    static func pending(_ current: ProtectedVault.PendingWithdrawal,
                        _ incoming: ProtectedVault.PendingWithdrawal, invalidatedIDs: Set<String> = []) throws -> ProtectedVault.PendingWithdrawal {
        guard current.destinationAddress.caseInsensitiveCompare(incoming.destinationAddress) == .orderedSame,
              current.pendingAddress.caseInsensitiveCompare(incoming.pendingAddress) == .orderedSame else { throw conflict() }
        let ignoreCompletion = current.startInvalidatedAt != nil
            || incoming.completionTransactionID.map { invalidatedIDs.contains($0.lowercased()) } == true
        var result = try ProtectedVault.PendingWithdrawal(id: current.id, destinationAddress: current.destinationAddress,
            pendingAddress: current.pendingAddress,
            transactionID: text(current.transactionID.isEmpty ? nil : current.transactionID,
                                incoming.transactionID.isEmpty ? nil : incoming.transactionID) ?? "",
            createdAt: current.createdAt,
            completionTransactionID: text(current.completionTransactionID, ignoreCompletion ? nil : incoming.completionTransactionID),
            completionOutcome: field(current.completionOutcome, ignoreCompletion ? nil : incoming.completionOutcome),
            outputIndex: field(current.outputIndex, incoming.outputIndex),
            covenantID: text(current.covenantID, incoming.covenantID),
            amountSompi: field(current.amountSompi, incoming.amountSompi),
            pendingBlockDAAScore: current.pendingBlockDAAScore ?? incoming.pendingBlockDAAScore,
            completionReviewRequested: current.completionReviewRequested ?? incoming.completionReviewRequested,
            completedAt: current.completedAt ?? (ignoreCompletion ? nil : incoming.completedAt))
        result.startInvalidatedAt = current.startInvalidatedAt
        return result
    }

    static func protectedVault(_ current: ProtectedVault, _ incoming: ProtectedVault) throws -> ProtectedVault {
        guard current.id == incoming.id, current.profileID == incoming.profileID,
              current.effectiveScriptVersion == incoming.effectiveScriptVersion,
              current.delayDays == incoming.delayDays, current.delayHours == incoming.delayHours,
              current.delayMinutes == incoming.delayMinutes,
              current.approvedAddresses.map({ $0.lowercased() }) == incoming.approvedAddresses.map({ $0.lowercased() }) else { throw conflict() }
        let receipts = try VaultSpendReceipt.merge(current.spendReceipts ?? [], incoming.spendReceipts ?? [])
        let invalidatedIDs = Set((current.spendReceipts ?? []).filter { $0.invalidatedAt != nil }.map { $0.transactionID.lowercased() })
        var withdrawals = current.pendingWithdrawals
        for item in incoming.pendingWithdrawals {
            if let index = withdrawals.firstIndex(where: {
                $0.id == item.id || (!$0.transactionID.isEmpty && !item.transactionID.isEmpty
                    && $0.transactionID.caseInsensitiveCompare(item.transactionID) == .orderedSame
                    && $0.pendingAddress.caseInsensitiveCompare(item.pendingAddress) == .orderedSame)
                    || ($0.pendingAddress.caseInsensitiveCompare(item.pendingAddress) == .orderedSame
                        && ($0.transactionID.isEmpty || item.transactionID.isEmpty))
            }) {
                withdrawals[index] = try pending(withdrawals[index], item, invalidatedIDs: invalidatedIDs)
            } else { withdrawals.append(item) }
        }
        let approvedTransaction: String?
        if let a = current.approvedWithdrawalTransactionID, let b = incoming.approvedWithdrawalTransactionID,
           a.caseInsensitiveCompare(b) != .orderedSame,
           receipts.contains(where: { $0.transactionID.caseInsensitiveCompare(a) == .orderedSame }),
           receipts.contains(where: { $0.transactionID.caseInsensitiveCompare(b) == .orderedSame }) {
            approvedTransaction = a
        } else { approvedTransaction = try text(current.approvedWithdrawalTransactionID, incoming.approvedWithdrawalTransactionID) }
        let fundingTransaction = try text(current.fundingTransactionID, incoming.fundingTransactionID)
        let status: ProtectedVault.Status
        if withdrawals.contains(where: { $0.isActive && !$0.transactionID.isEmpty }) {
            status = .pendingWithdrawal
        } else if !current.fundingOutpoints.isEmpty { status = current.status == .incompatibleFunding ? .incompatibleFunding : .active }
        else if current.status == .spent || approvedTransaction != nil { status = .spent }
        else if current.status == .pendingWithdrawal && withdrawals.contains(where: { $0.completedAt != nil }) {
            status = .spent
        } else if current.status == .localDraft && fundingTransaction != nil { status = .fundingBroadcast }
        else { status = current.status }
        var result = try ProtectedVault(id: current.id, profileID: current.profileID, name: current.name,
            amount: current.amount, usesSendMaxFunding: current.usesSendMaxFunding,
            approvedAddresses: current.approvedAddresses,
            recoveryAddress: text(current.recoveryAddress, incoming.recoveryAddress),
            recoveryPath: field(current.recoveryPath, incoming.recoveryPath),
            delayDays: current.delayDays, delayHours: current.delayHours, delayMinutes: current.delayMinutes,
            ownerDerivationIndex: field(current.ownerDerivationIndex, incoming.ownerDerivationIndex),
            ownerPublicKey: text(current.ownerPublicKey, incoming.ownerPublicKey),
            redeemScriptHex: text(current.redeemScriptHex, incoming.redeemScriptHex),
            vaultAddress: text(current.vaultAddress, incoming.vaultAddress), createdAt: current.createdAt,
            status: status,
            fundingTransactionID: fundingTransaction,
            approvedWithdrawalTransactionID: approvedTransaction,
            fundedAt: current.fundedAt ?? incoming.fundedAt, lockedSompi: current.lockedSompi,
            fundingOutpoints: current.fundingOutpoints, covenantIDs: current.covenantIDs,
            pendingWithdrawals: withdrawals, archivedAt: current.archivedAt,
            scriptVersion: current.scriptVersion, spendReceipts: receipts.isEmpty ? nil : receipts,
            fundingAttempt: VaultFundingAttempt.merge(current.fundingAttempt, incoming.fundingAttempt))
        // Local edits win. Older records without preferences can recover them
        // from a newer backup; legacy backups must never erase local choices.
        result.fundingPreferences = current.fundingPreferences ?? incoming.fundingPreferences
        return result
    }

    static func timeLocked(_ current: TimeLockedVaultSetupDraft,
                           _ incoming: TimeLockedVaultSetupDraft) throws -> TimeLockedVaultSetupDraft {
        guard current.id == incoming.id, current.profileID == incoming.profileID,
              current.effectiveScriptVersion == incoming.effectiveScriptVersion else { throw conflict() }
        var result = current
        result.fundingAttempt = try VaultFundingAttempt.merge(current.fundingAttempt, incoming.fundingAttempt)
        result.destination = try text(current.destination.isEmpty ? nil : current.destination,
                                      incoming.destination.isEmpty ? nil : incoming.destination) ?? ""
        result.nonceHex = try text(current.nonceHex, incoming.nonceHex)
        result.locktimeDAA = try field(current.locktimeDAA, incoming.locktimeDAA)
        result.ownerDerivationIndex = try field(current.ownerDerivationIndex, incoming.ownerDerivationIndex)
        result.ownerPublicKey = try text(current.ownerPublicKey, incoming.ownerPublicKey)
        result.redeemScriptHex = try text(current.redeemScriptHex, incoming.redeemScriptHex)
        result.vaultAddress = try text(current.vaultAddress, incoming.vaultAddress)
        result.amountSompi = try field(current.amountSompi, incoming.amountSompi)
        result.covenantID = try text(current.covenantID, incoming.covenantID)
        result.fundingTransactionID = try text(current.fundingTransactionID, incoming.fundingTransactionID)
        result.fundingOutputIndex = try field(current.fundingOutputIndex, incoming.fundingOutputIndex)
        let receipts = try VaultSpendReceipt.merge(current.spendReceipts ?? [], incoming.spendReceipts ?? [])
        let invalidated = Set((current.spendReceipts ?? []).filter { $0.invalidatedAt != nil }.map { $0.transactionID.lowercased() })
        result.claimTransactionID = try text(current.claimTransactionID,
            incoming.claimTransactionID.flatMap { invalidated.contains($0.lowercased()) ? nil : $0 })
        result.spendReceipts = receipts.isEmpty ? nil : receipts
        if result.claimTransactionID != nil { result.step = .spent }
        else if result.fundingTransactionID != nil { result.step = .funded }
        return result
    }

    static func setup(_ current: ProtectedVaultSetupDraft,
                      _ incoming: ProtectedVaultSetupDraft) throws -> ProtectedVaultSetupDraft {
        guard current.id == incoming.id, current.profileID == incoming.profileID,
              current.effectiveScriptVersion == incoming.effectiveScriptVersion,
              current.approvedAddressCount == incoming.approvedAddressCount,
              current.delayDays == incoming.delayDays, current.delayHours == incoming.delayHours,
              current.delayMinutes == incoming.delayMinutes, current.recoveryPath == incoming.recoveryPath else { throw conflict() }
        var result = current
        result.fundingPreferences = current.fundingPreferences ?? incoming.fundingPreferences
        if current.approvedAddresses.isEmpty { result.approvedAddresses = incoming.approvedAddresses }
        else if !incoming.approvedAddresses.isEmpty && current.approvedAddresses.map({ $0.lowercased() }) != incoming.approvedAddresses.map({ $0.lowercased() }) { throw conflict() }
        result.recoveryAddress = try text(current.recoveryAddress.isEmpty ? nil : current.recoveryAddress,
                                          incoming.recoveryAddress.isEmpty ? nil : incoming.recoveryAddress) ?? ""
        return result
    }
}

private struct ProtectedVaultPersistentState: Codable {
    var version = 1
    var vaults: [ProtectedVault] = []
    var setupDrafts: [ProtectedVaultSetupDraft] = []
    var timeLockedSetupDrafts: [TimeLockedVaultSetupDraft]? = nil
    var lastOpenedAtByItemKey: [String: Date] = [:]
    var walletFingerprintsByProfileID: [String: String] = [:]
    var refreshStatesByVaultID: [String: ProtectedVaultRefreshState]? = nil
    var historyBodiesByProfileID: [String: [VaultHistoryBody]]? = nil
}

enum VaultRefreshFailure {
    enum Phase { case status, output, fee }
    static func message(_ error: Error, phase: Phase = .status, storageError: String? = nil) -> String {
        if let storageError { return storageError }
        if let error = error as? ExternalVaultDiscoveryError { return error.localizedDescription }
        if error is URLError { return "The vault service could not be reached. Check the connection and retry." }
        switch phase {
        case .status: return "The vault's on-chain status could not be verified. Retry the status check."
        case .output: return "The vault output could not be verified against its saved rules. Retry the output check."
        case .fee: return "Vault status was verified, but a safe claim fee could not be prepared. Retry the fee check."
        }
    }
}

struct ProtectedVaultRefreshInfo: Codable, Equatable {
    let checkedAt: Date
    let network: String
    let nodeLabel: String
    var currentDAAScore: UInt64? = nil
    // Outpoint -> block DAA score for completed, verified maturity reviews.
    var matureReviewOutpoints: [String: UInt64]? = nil
}

struct ProtectedVaultRefreshState: Codable, Equatable {
    private(set) var isRefreshing = false
    private(set) var lastSuccessfulInfo: ProtectedVaultRefreshInfo?
    private(set) var lastAttemptAt: Date?
    private(set) var attemptedNetwork: String?
    private(set) var attemptedNodeLabel: String?
    private(set) var errorMessage: String?

    var isStale: Bool { errorMessage != nil }

    init(lastSuccessfulInfo: ProtectedVaultRefreshInfo? = nil) {
        self.lastSuccessfulInfo = lastSuccessfulInfo
    }

    mutating func begin(at date: Date, network: String, nodeLabel: String) {
        isRefreshing = true
        lastAttemptAt = date
        attemptedNetwork = network
        attemptedNodeLabel = nodeLabel
    }

    mutating func succeed(with info: ProtectedVaultRefreshInfo) {
        isRefreshing = false
        lastSuccessfulInfo = info
        lastAttemptAt = info.checkedAt
        attemptedNetwork = info.network
        attemptedNodeLabel = info.nodeLabel
        errorMessage = nil
    }

    mutating func updateCachedInfo(_ info: ProtectedVaultRefreshInfo) {
        lastSuccessfulInfo = info
    }

    mutating func fail(message: String) {
        isRefreshing = false
        errorMessage = message
    }

    func statusTitle(lastKnown: String) -> String {
        // Cached status is informational. Errors remain visible separately, and
        // spending still verifies the exact live output before signing/broadcast.
        isStale && lastSuccessfulInfo == nil ? "Unavailable" : lastKnown
    }

    // An obsolete request must not end a newer request or erase its result.
    mutating func interrupt(ifStartedAt date: Date) -> Bool {
        guard isRefreshing, lastAttemptAt == date else { return false }
        markInterrupted()
        return true
    }

    mutating func markInterrupted() {
        fail(message: "The previous refresh did not finish. Retry to verify current on-chain data.")
    }
}

enum VaultLastOpenedOrder {
    static func precedes(
        id lhsID: UUID,
        createdAt lhsCreatedAt: Date,
        lastOpenedAt lhsOpenedAt: Date?,
        id rhsID: UUID,
        createdAt rhsCreatedAt: Date,
        lastOpenedAt rhsOpenedAt: Date?
    ) -> Bool {
        switch (lhsOpenedAt, rhsOpenedAt) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate > rhsDate
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }
        if lhsCreatedAt != rhsCreatedAt { return lhsCreatedAt > rhsCreatedAt }
        return lhsID.uuidString < rhsID.uuidString
    }
}

enum VaultArchiveRecordType {
    case protected
    case timeLocked
}

@MainActor
enum ProtectedVaultNodeLabel {
    static func make(preferences: AppPreferences) -> String {
        guard preferences.activeNodeMode == .custom,
              let components = URLComponents(string: preferences.activeCustomNodeURL),
              let host = components.host else {
            return preferences.activeNodeMode.title
        }
        let port = components.port.map { ":\($0)" } ?? ""
        return "\(host)\(port)"
    }
}

enum CovenantDAAMaturity {
    // Rusty Kaspa check_tx_is_finalized uses lock_time < context DAA.
    static func timeLockIsSpendable(currentDAA: UInt64, locktimeDAA: UInt64) -> Bool {
        currentDAA > locktimeDAA
    }
    // check_sequence_lock: input DAA + relative delay - 1 < context DAA.
    static func pendingThreshold(blockDAA: UInt64, delayDAA: UInt64) -> UInt64? {
        let threshold = blockDAA.addingReportingOverflow(delayDAA)
        guard blockDAA > 0, !threshold.overflow else { return nil }
        return threshold.partialValue
    }

    static func pendingIsSpendable(currentDAA: UInt64, blockDAA: UInt64, delayDAA: UInt64) -> Bool {
        guard let threshold = pendingThreshold(blockDAA: blockDAA, delayDAA: delayDAA) else { return false }
        return currentDAA >= threshold
    }
}

enum ProtectedVaultMaturityPresentation {
    static func isMature(_ vault: ProtectedVault, info: ProtectedVaultRefreshInfo?,
                         network: String, nodeLabel: String) -> Bool {
        guard vault.status == .pendingWithdrawal, let info,
              info.network == network, info.nodeLabel == nodeLabel,
              let score = info.currentDAAScore else { return false }
        let pending = vault.pendingWithdrawals.filter(\.isActive)
        let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
        guard minutes > 0, !pending.isEmpty else { return false }
        let delay = UInt64(minutes) * 600
        return pending.allSatisfy { item in
            guard item.pendingOutpoint != nil, let block = item.pendingBlockDAAScore else { return false }
            return CovenantDAAMaturity.pendingIsSpendable(currentDAA: score, blockDAA: block, delayDAA: delay)
        }
    }

    static func hasReview(_ pending: ProtectedVault.PendingWithdrawal, info: ProtectedVaultRefreshInfo?) -> Bool {
        guard let outpoint = pending.pendingOutpoint, let block = pending.pendingBlockDAAScore else { return false }
        return info?.matureReviewOutpoints?[outpoint] == block
    }
}

enum CovenantNetworkPolicy {
    static func supports(_ network: KaspaNetwork) -> Bool {
        network == .mainnet || network == .testnet10
    }
    static func permitsLocalSigning(_ network: KaspaNetwork) -> Bool { network == .testnet10 }
    static func requireCurrentReview(_ initial: VaultRefreshCoordinator.Context,
                                     current: VaultRefreshCoordinator.Context,
                                     accountID: UUID, selectedAccountID: UUID?) throws {
        guard initial == current, accountID == selectedAccountID else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
    }

    static func hasExpectedAddressPrefix(_ address: String, network: KaspaNetwork) -> Bool {
        address.hasPrefix(network.addressPrefix)
    }

}

enum CovenantCreationPolicy {
    static let protectedScriptVersion = 4
    static let timeLockedScriptVersion = 3
    static func maximumFee(version: Int, timeLocked: Bool = false) -> UInt64 {
        version >= (timeLocked ? 3 : 4) ? 1_000_000_000 : 10_000_000
    }
}

struct ProtectedVaultFundingPreferences: Codable, Equatable {
    var amountText = ""
    var sendMax = false
    var changeAddressIndex: Int? = nil
    var feeChoiceRawValue = "normal"
    var customFeeText = ""
}

/// Immutable navigation payload; no destination depends on partially published funding state.
struct ProtectedVaultFundingSession: Hashable {
    let id = UUID()
    let vault: ProtectedVault
    let selectedUTXOs: [WalletUTXO]
    let preferences: ProtectedVaultFundingPreferences
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// A completed broadcast may return to its status screen even while local history
/// is incomplete or a reorg is being verified. This grants navigation, not spend authority.
struct VaultBroadcastReturnContext {
    let vaultID: UUID
    let profileID: UUID
    let network: String

    func canReturn(to vault: ProtectedVault?, selectedProfileID: UUID?, network: String) -> Bool {
        guard let vault else { return false }
        return vault.id == vaultID && vault.profileID == profileID
            && selectedProfileID == profileID && network == self.network
    }
}

/// Exact identity of a withdrawal review, independent of display estimates and timers.
struct ProtectedVaultWithdrawalReviewSelection: Equatable {
    let vaultID: UUID
    let selectedAccountID: UUID?
    let context: VaultRefreshCoordinator.Context
    let path: String
    let destination: String
    let source: WalletUTXO
    let pendingID: UUID?
    let pendingBlockDAA: UInt64?
    let ruleIdentity: [String]
    let signingIdentity: [String]
}

/// Serializes preparation and rejects obsolete results without creating signing sessions.
@MainActor
final class ProtectedVaultWithdrawalReviewCoordinator: ObservableObject {
    @Published private(set) var isPreparing = false
    private(set) var generation = UUID()
    private var selection: ProtectedVaultWithdrawalReviewSelection?
    private var completed = false
    private var automaticAttempts = 0
    private var task: Task<Void, Never>?

    func isCurrent(_ token: UUID) -> Bool { generation == token && !Task.isCancelled }
    func matchesSelection(_ selection: ProtectedVaultWithdrawalReviewSelection?) -> Bool { self.selection == selection }

    @discardableResult
    func submit(_ selection: ProtectedVaultWithdrawalReviewSelection, force: Bool = false,
                operation: @escaping @MainActor (UUID) async -> Bool) -> Task<Void, Never>? {
        if !force, self.selection == selection, isPreparing || completed || automaticAttempts >= 5 { return task }
        if force || self.selection != selection { automaticAttempts = 0 }
        automaticAttempts += 1
        let previous = task
        previous?.cancel()
        let token = UUID()
        generation = token; self.selection = selection; completed = false; isPreparing = true
        task = Task { @MainActor in
            await previous?.value
            await Task.yield()
            guard self.isCurrent(token) else { return }
            let success = await operation(token)
            guard self.isCurrent(token) else { return }
            self.completed = success
            self.isPreparing = false
        }
        return task
    }

    func cancel() {
        generation = UUID(); selection = nil; completed = false; automaticAttempts = 0; isPreparing = false
        task?.cancel()
    }
}

@MainActor
enum VaultPostBroadcastVerification {
    static func run(delays: [UInt64] = [0, 1, 2, 4, 8], isCurrent: () -> Bool,
                    pause: (UInt64) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
                    verify: () async throws -> Void) async throws {
        for (index, delay) in delays.enumerated() {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            if delay > 0 { try await pause(delay) }
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            do {
                try await verify()
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                return
            }
            catch {
                try Task.checkCancellation()
                guard isCurrent() else { throw CancellationError() }
                guard error is ExternalVaultDiscoveryError, index + 1 < delays.count else { throw error }
            }
        }
    }
}

struct ProtectedVaultSetupDraft: Codable, Equatable, Identifiable {
    enum Step: String, Codable {
        case rules
        case review
        case destinations
        case reviewDetails
    }

    let id: UUID
    let profileID: UUID
    let createdAt: Date
    var approvedAddressCount: Int
    var approvedAddresses: [String]
    var recoveryAddress: String
    var recoveryPath: ProtectedVault.RecoveryPath
    var delayDays: Int
    var delayHours: Int
    var delayMinutes: Int
    var selectedUTXOIDs: [String]
    var feeChoiceRawValue: String
    var customFeeText: String
    var step: Step
    var fundingPreferences: ProtectedVaultFundingPreferences? = nil
    var scriptVersion: Int? = nil
    var effectiveScriptVersion: Int { scriptVersion ?? 2 }

    init(
        id: UUID = UUID(),
        profileID: UUID,
        createdAt: Date = .now,
        approvedAddressCount: Int,
        approvedAddresses: [String],
        recoveryAddress: String,
        recoveryPath: ProtectedVault.RecoveryPath,
        delayDays: Int,
        delayHours: Int,
        delayMinutes: Int,
        selectedUTXOIDs: [String],
        feeChoiceRawValue: String = "normal",
        customFeeText: String = "",
        step: Step = .review,
        scriptVersion: Int? = nil,
        fundingPreferences: ProtectedVaultFundingPreferences? = nil
    ) {
        self.fundingPreferences = fundingPreferences
        self.scriptVersion = scriptVersion
        self.id = id
        self.profileID = profileID
        self.createdAt = createdAt
        self.approvedAddressCount = approvedAddressCount
        self.approvedAddresses = approvedAddresses
        self.recoveryAddress = recoveryAddress
        self.recoveryPath = recoveryPath
        self.delayDays = delayDays
        self.delayHours = delayHours
        self.delayMinutes = delayMinutes
        self.selectedUTXOIDs = selectedUTXOIDs
        self.feeChoiceRawValue = feeChoiceRawValue
        self.customFeeText = customFeeText
        self.step = step
    }

    func reassociated(to profileID: UUID) -> Self {
        Self(id: id, profileID: profileID, createdAt: createdAt,
             approvedAddressCount: approvedAddressCount,
             approvedAddresses: approvedAddresses, recoveryAddress: recoveryAddress,
             recoveryPath: recoveryPath, delayDays: delayDays,
             delayHours: delayHours, delayMinutes: delayMinutes,
             selectedUTXOIDs: selectedUTXOIDs, feeChoiceRawValue: feeChoiceRawValue,
             customFeeText: customFeeText, step: step, scriptVersion: scriptVersion, fundingPreferences: fundingPreferences)
    }
}

struct TimeLockedVaultSetupDraft: Codable, Equatable, Identifiable {
    enum Step: String, Codable {
        case rules
        case fundingDetails
        case funded
        case spent
    }

    let id: UUID
    var profileID: UUID
    let createdAt: Date
    var name: String? = nil
    var unlockDate: Date
    var selectedUTXOIDs: [String]
    var destination: String
    var amountText: String
    var changeAddressIndex: Int?
    var usesCustomFee: Bool
    var customFeeText: String
    var nonceHex: String?
    var scriptVersion: Int? = nil
    var effectiveScriptVersion: Int { scriptVersion ?? 1 }
    var locktimeDAA: UInt64?
    var ownerDerivationIndex: UInt32?
    var ownerPublicKey: String?
    var redeemScriptHex: String?
    var vaultAddress: String?
    var amountSompi: UInt64?
    var covenantID: String?
    var fundingTransactionID: String?
    var fundingAttempt: VaultFundingAttempt? = nil
    var fundingOutputIndex: UInt32? = nil
    var claimTransactionID: String?
    var spendReceipts: [VaultSpendReceipt]? = nil
    var archivedAt: Date?
    var step: Step

    init(
        id: UUID = UUID(),
        profileID: UUID,
        createdAt: Date = .now,
        unlockDate: Date,
        selectedUTXOIDs: [String],
        destination: String = "",
        amountText: String = "",
        changeAddressIndex: Int? = nil,
        usesCustomFee: Bool = false,
        customFeeText: String = "",
        nonceHex: String? = nil,
        locktimeDAA: UInt64? = nil,
        ownerDerivationIndex: UInt32? = nil,
        ownerPublicKey: String? = nil,
        redeemScriptHex: String? = nil,
        vaultAddress: String? = nil,
        amountSompi: UInt64? = nil,
        covenantID: String? = nil,
        fundingTransactionID: String? = nil,
        fundingOutputIndex: UInt32? = nil,
        claimTransactionID: String? = nil,
        archivedAt: Date? = nil,
        step: Step = .rules,
        scriptVersion: Int? = nil
    ) {
        self.scriptVersion = scriptVersion
        self.id = id
        self.profileID = profileID
        self.createdAt = createdAt
        self.unlockDate = unlockDate
        self.selectedUTXOIDs = selectedUTXOIDs
        self.destination = destination
        self.amountText = amountText
        self.changeAddressIndex = changeAddressIndex
        self.usesCustomFee = usesCustomFee
        self.customFeeText = customFeeText
        self.nonceHex = nonceHex
        self.locktimeDAA = locktimeDAA
        self.ownerDerivationIndex = ownerDerivationIndex
        self.ownerPublicKey = ownerPublicKey
        self.redeemScriptHex = redeemScriptHex
        self.vaultAddress = vaultAddress
        self.amountSompi = amountSompi
        self.covenantID = covenantID
        self.fundingTransactionID = fundingTransactionID
        self.fundingOutputIndex = fundingOutputIndex
        self.claimTransactionID = claimTransactionID
        self.archivedAt = archivedAt
        self.step = step
    }

    var claimIsAwaitingAcceptance: Bool {
        guard let claimTransactionID else { return false }
        return (spendReceipts ?? []).contains {
            $0.kind == .timeClaim && $0.invalidatedAt == nil && $0.acceptancePending == true
                && $0.transactionID.caseInsensitiveCompare(claimTransactionID) == .orderedSame
        }
    }

    var fundingOutpoint: String? {
        guard let transactionID = fundingTransactionID, let index = fundingOutputIndex else { return nil }
        return "\(transactionID.lowercased()):\(index)"
    }

    func reidentified(to id: UUID, observedAt: Date? = nil) -> Self {
        var copy = Self(id: id, profileID: profileID, createdAt: observedAt ?? createdAt, unlockDate: unlockDate,
            selectedUTXOIDs: selectedUTXOIDs, destination: destination, amountText: amountText,
            changeAddressIndex: changeAddressIndex, usesCustomFee: usesCustomFee, customFeeText: customFeeText,
            nonceHex: nonceHex, locktimeDAA: locktimeDAA, ownerDerivationIndex: ownerDerivationIndex,
            ownerPublicKey: ownerPublicKey, redeemScriptHex: redeemScriptHex, vaultAddress: vaultAddress,
            amountSompi: amountSompi, covenantID: covenantID, fundingTransactionID: fundingTransactionID,
            fundingOutputIndex: fundingOutputIndex, claimTransactionID: claimTransactionID,
            archivedAt: archivedAt, step: step, scriptVersion: scriptVersion)
        copy.name = name
        copy.spendReceipts = spendReceipts
        return copy
    }

    func reassociated(to profileID: UUID) -> Self {
        var copy = self
        copy.profileID = profileID
        return copy
    }

    var displayName: String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedName.isEmpty ? "Time Locked Vault" : trimmedName
    }
}

struct ProtectedVault: Identifiable, Codable, Equatable {
    struct PendingWithdrawal: Codable, Equatable, Identifiable {
        enum CompletionOutcome: String, Codable {
            case recovery
            case delayCompleted
        }

        let id: UUID
        let destinationAddress: String
        let pendingAddress: String
        let transactionID: String
        let completionTransactionID: String?
        let completionOutcome: CompletionOutcome?
        let createdAt: Date
        let outputIndex: UInt32?
        let covenantID: String?
        let amountSompi: UInt64?
        var pendingOutpoint: String? {
            guard transactionID.count == 64, transactionID.allSatisfy(\.isHexDigit) else { return nil }
            return "\(transactionID.lowercased()):\(outputIndex ?? 0)"
        }
        func matches(_ utxo: WalletUTXO) -> Bool {
            pendingOutpoint == utxo.id.lowercased()
                && (covenantID == nil || covenantID?.lowercased() == utxo.covenantID?.lowercased())
                && (amountSompi == nil || amountSompi == utxo.amount)
        }
        let pendingBlockDAAScore: UInt64?
        let completionReviewRequested: Bool?
        let completedAt: Date?
        var startInvalidatedAt: Date? = nil
        var isActive: Bool { completedAt == nil && startInvalidatedAt == nil }

        init(id: UUID = UUID(), destinationAddress: String, pendingAddress: String,
             transactionID: String, createdAt: Date = .now,
             completionTransactionID: String? = nil,
             completionOutcome: CompletionOutcome? = nil,
             outputIndex: UInt32? = nil, covenantID: String? = nil, amountSompi: UInt64? = nil,
             pendingBlockDAAScore: UInt64? = nil,
             completionReviewRequested: Bool? = nil, completedAt: Date? = nil) {
            self.id = id
            self.destinationAddress = destinationAddress
            self.pendingAddress = pendingAddress
            self.transactionID = transactionID
            self.completionTransactionID = completionTransactionID
            self.completionOutcome = completionOutcome
            self.createdAt = createdAt
            self.outputIndex = outputIndex
            self.covenantID = covenantID
            self.amountSompi = amountSompi
            self.pendingBlockDAAScore = pendingBlockDAAScore
            self.completionReviewRequested = completionReviewRequested
            self.completedAt = completedAt
        }
    }

    enum RecoveryPath: String, Codable, CaseIterable, Identifiable {
        case emergencyAnytime = "Emergency Recovery 24/7"
        case cancelPendingWithdrawal = "Cancel pending withdrawal only"

        var id: Self { self }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            switch value {
            case "Cancel pending withdrawal only":
                self = .cancelPendingWithdrawal
            case "Emergency recovery at any time", "Emergency Recovery 24/7":
                self = .emergencyAnytime
            default:
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unknown protected vault recovery path: \(value)"
                )
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    enum Status: String, Codable {
        case localDraft
        case fundingBroadcast
        case active
        case pendingWithdrawal
        case incompatibleFunding
        case spent

        var title: String {
            switch self {
            case .localDraft: "Awaiting Funding"
            case .fundingBroadcast: "Transaction Being Broadcasted"
            case .active: "Funded"
            case .pendingWithdrawal: "Security Delay in Progress"
            case .incompatibleFunding: "Needs Attention"
            case .spent: "Spent"
            }
        }
    }

    let id: UUID
    let profileID: UUID
    var name: String?
    var amount: Decimal
    var usesSendMaxFunding: Bool
    var fundingPreferences: ProtectedVaultFundingPreferences? = nil
    var fundingAttempt: VaultFundingAttempt? = nil
    let approvedAddress: String
    let approvedAddresses: [String]
    let recoveryAddress: String?
    let recoveryPath: RecoveryPath?
    let delayDays: Int
    let delayHours: Int
    let delayMinutes: Int
    let scriptVersion: Int?
    var effectiveScriptVersion: Int { scriptVersion ?? 2 }
    var maximumFeeSompi: UInt64 { CovenantCreationPolicy.maximumFee(version: effectiveScriptVersion) }
    let ownerDerivationIndex: Int?
    let ownerPublicKey: String?
    let redeemScriptHex: String?
    let vaultAddress: String?
    let createdAt: Date
    let status: Status
    let fundingTransactionID: String?
    let approvedWithdrawalTransactionID: String?
    let fundedAt: Date?
    let lockedSompi: UInt64?
    let fundingOutpoints: [String]
    let covenantIDs: [String]
    let pendingWithdrawals: [PendingWithdrawal]
    var archivedAt: Date?
    var spendReceipts: [VaultSpendReceipt]? = nil

    init(
        id: UUID = UUID(),
        profileID: UUID,
        name: String? = nil,
        amount: Decimal,
        usesSendMaxFunding: Bool = false,
        approvedAddresses: [String],
        recoveryAddress: String? = nil,
        recoveryPath: RecoveryPath? = nil,
        delayDays: Int,
        delayHours: Int,
        delayMinutes: Int,
        ownerDerivationIndex: Int? = nil,
        ownerPublicKey: String? = nil,
        redeemScriptHex: String? = nil,
        vaultAddress: String? = nil,
        createdAt: Date = .now,
        status: Status = .localDraft,
        fundingTransactionID: String? = nil,
        approvedWithdrawalTransactionID: String? = nil,
        fundedAt: Date? = nil,
        lockedSompi: UInt64? = nil,
        fundingOutpoints: [String] = [],
        covenantIDs: [String] = [],
        pendingWithdrawals: [PendingWithdrawal] = [],
        archivedAt: Date? = nil,
        scriptVersion: Int? = nil,
        spendReceipts: [VaultSpendReceipt]? = nil,
        fundingAttempt: VaultFundingAttempt? = nil
    ) {
        self.fundingAttempt = fundingAttempt
        self.id = id
        self.spendReceipts = spendReceipts
        self.scriptVersion = scriptVersion
        self.profileID = profileID
        self.name = name
        self.amount = amount
        self.usesSendMaxFunding = usesSendMaxFunding
        precondition(!approvedAddresses.isEmpty)
        self.approvedAddress = approvedAddresses[0]
        self.approvedAddresses = approvedAddresses
        self.recoveryAddress = recoveryAddress
        self.recoveryPath = recoveryPath
        self.delayDays = delayDays
        self.delayHours = delayHours
        self.delayMinutes = delayMinutes
        self.ownerDerivationIndex = ownerDerivationIndex
        self.ownerPublicKey = ownerPublicKey
        self.redeemScriptHex = redeemScriptHex
        self.vaultAddress = vaultAddress
        self.createdAt = createdAt
        self.status = status
        self.fundingTransactionID = fundingTransactionID
        self.approvedWithdrawalTransactionID = approvedWithdrawalTransactionID
        self.fundedAt = fundedAt
        self.lockedSompi = lockedSompi
        self.fundingOutpoints = fundingOutpoints
        self.covenantIDs = covenantIDs
        self.pendingWithdrawals = pendingWithdrawals
        self.archivedAt = archivedAt
    }

    var delaySummary: String {
        var components: [String] = []
        if delayDays > 0 {
            components.append("\(delayDays) \(delayDays == 1 ? "day" : "days")")
        }
        if delayHours > 0 {
            components.append("\(delayHours) \(delayHours == 1 ? "hour" : "hours")")
        }
        if delayMinutes > 0 {
            components.append("\(delayMinutes) \(delayMinutes == 1 ? "minute" : "minutes")")
        }
        return components.joined(separator: ", ")
    }

    var lockedAmount: Decimal? {
        lockedSompi.map { Decimal($0) / Decimal(100_000_000) }
    }

    var displayName: String {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedName.isEmpty ? "Protected Vault" : trimmedName
    }

    private enum CodingKeys: String, CodingKey {
        case id, profileID, name, amount, usesSendMaxFunding, fundingPreferences, fundingAttempt, approvedAddress, approvedAddresses, recoveryAddress, recoveryPath, delayDays, delayHours
        case delayMinutes, ownerDerivationIndex, ownerPublicKey, redeemScriptHex
        case vaultAddress, createdAt, status, fundingTransactionID, approvedWithdrawalTransactionID, fundedAt
        case lockedSompi, fundingOutpoints, covenantIDs, pendingWithdrawals, archivedAt, scriptVersion, spendReceipts
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        profileID = try values.decode(UUID.self, forKey: .profileID)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        amount = try values.decode(Decimal.self, forKey: .amount)
        usesSendMaxFunding = try values.decodeIfPresent(Bool.self, forKey: .usesSendMaxFunding) ?? false
        fundingPreferences = try values.decodeIfPresent(ProtectedVaultFundingPreferences.self, forKey: .fundingPreferences)
        fundingAttempt = try values.decodeIfPresent(VaultFundingAttempt.self, forKey: .fundingAttempt)
        approvedAddress = try values.decode(String.self, forKey: .approvedAddress)
        approvedAddresses = try values.decodeIfPresent([String].self, forKey: .approvedAddresses)
            ?? [approvedAddress]
        recoveryAddress = try values.decodeIfPresent(String.self, forKey: .recoveryAddress)
        recoveryPath = try values.decodeIfPresent(RecoveryPath.self, forKey: .recoveryPath)
        scriptVersion = try values.decodeIfPresent(Int.self, forKey: .scriptVersion)
        guard [2, 3, 4].contains(scriptVersion ?? 2),
              (scriptVersion ?? 2) < 3 || recoveryPath == .emergencyAnytime else {
            throw DecodingError.dataCorruptedError(forKey: .scriptVersion, in: values,
                debugDescription: "Unsupported vault version or recovery policy")
        }
        delayDays = try values.decode(Int.self, forKey: .delayDays)
        delayHours = try values.decode(Int.self, forKey: .delayHours)
        delayMinutes = try values.decode(Int.self, forKey: .delayMinutes)
        ownerDerivationIndex = try values.decodeIfPresent(Int.self, forKey: .ownerDerivationIndex)
        ownerPublicKey = try values.decodeIfPresent(String.self, forKey: .ownerPublicKey)
        redeemScriptHex = try values.decodeIfPresent(String.self, forKey: .redeemScriptHex)
        vaultAddress = try values.decodeIfPresent(String.self, forKey: .vaultAddress)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        status = try values.decodeIfPresent(Status.self, forKey: .status) ?? .localDraft
        fundingTransactionID = try values.decodeIfPresent(String.self, forKey: .fundingTransactionID)
        approvedWithdrawalTransactionID = try values.decodeIfPresent(String.self, forKey: .approvedWithdrawalTransactionID)
        fundedAt = try values.decodeIfPresent(Date.self, forKey: .fundedAt)
        lockedSompi = try values.decodeIfPresent(UInt64.self, forKey: .lockedSompi)
        fundingOutpoints = try values.decodeIfPresent([String].self, forKey: .fundingOutpoints) ?? []
        covenantIDs = try values.decodeIfPresent([String].self, forKey: .covenantIDs) ?? []
        pendingWithdrawals = try values.decodeIfPresent([PendingWithdrawal].self, forKey: .pendingWithdrawals) ?? []
        spendReceipts = try values.decodeIfPresent([VaultSpendReceipt].self, forKey: .spendReceipts)
        archivedAt = try values.decodeIfPresent(Date.self, forKey: .archivedAt)
    }
}

extension ProtectedVault {
    func reassociated(to profileID: UUID) -> Self {
        var result = Self(id: id, profileID: profileID, name: name, amount: amount,
             usesSendMaxFunding: usesSendMaxFunding,
             approvedAddresses: approvedAddresses,
             recoveryAddress: recoveryAddress, recoveryPath: recoveryPath,
             delayDays: delayDays, delayHours: delayHours,
             delayMinutes: delayMinutes, ownerDerivationIndex: ownerDerivationIndex,
             ownerPublicKey: ownerPublicKey, redeemScriptHex: redeemScriptHex,
             vaultAddress: vaultAddress, createdAt: createdAt, status: status,
             fundingTransactionID: fundingTransactionID,
             approvedWithdrawalTransactionID: approvedWithdrawalTransactionID,
             fundedAt: fundedAt, lockedSompi: lockedSompi,
             fundingOutpoints: fundingOutpoints, covenantIDs: covenantIDs,
             pendingWithdrawals: pendingWithdrawals, archivedAt: archivedAt,
             scriptVersion: scriptVersion, spendReceipts: spendReceipts)
        result.fundingPreferences = fundingPreferences
        result.fundingAttempt = fundingAttempt
        return result
    }
}

struct ProtectedVaultDescriptor: Decodable, Equatable {
    let ownerDerivationIndex: Int
    let ownerDerivationPath: String
    let ownerPublicKey: String
    let redeemScriptHex: String
    let scriptHashHex: String
    let vaultAddress: String
    let delayDAA: UInt64
    let scriptVersion: Int?
    let recoveryAddress: String?
    let recoveryPath: String?
    var fundingDescriptorJSON: String? = nil

    enum CodingKeys: String, CodingKey {
        case ownerDerivationIndex = "owner_derivation_index"
        case ownerDerivationPath = "owner_derivation_path"
        case ownerPublicKey = "owner_public_key"
        case redeemScriptHex = "redeem_script_hex"
        case scriptHashHex = "script_hash_hex"
        case vaultAddress = "vault_address"
        case delayDAA = "delay_daa"
        case scriptVersion = "script_version"
        case recoveryAddress = "recovery_address"
        case recoveryPath = "recovery_path"
    }
}

struct ProtectedVaultPendingDescriptor: Decodable, Equatable {
    let pendingAddress: String
    let redeemScriptHex: String
    let destinationAddress: String
    let recoveryAddress: String
    let delayDAA: UInt64

    enum CodingKeys: String, CodingKey {
        case pendingAddress = "pending_address"
        case redeemScriptHex = "redeem_script_hex"
        case destinationAddress = "destination_address"
        case recoveryAddress = "recovery_address"
        case delayDAA = "delay_daa"
    }
}

struct ProtectedVaultFundingPlan: Equatable {
    let inputs: [WalletUTXO]
    let depositSompi: UInt64
    let feeSompi: UInt64
    let inputTotalSompi: UInt64
    let changeSompi: UInt64

    init(inputs: [WalletUTXO], depositSompi: UInt64, feeSompi: UInt64) throws {
        guard !inputs.isEmpty else { throw ProtectedVaultFundingPlanError.noInputs }
        guard inputs.count <= UTXOCoinControlStore.maximumSelectedUTXOs else {
            throw ProtectedVaultFundingPlanError.tooManyInputs
        }
        guard Set(inputs.map(\.id)).count == inputs.count else {
            throw ProtectedVaultFundingPlanError.duplicateInput
        }
        guard depositSompi > 0 else { throw ProtectedVaultFundingPlanError.invalidDepositAmount }
        guard feeSompi > 0 else { throw ProtectedVaultFundingPlanError.invalidFee }
        let inputTotalSompi = try inputs.reduce(UInt64(0)) { total, input in
            let next = total.addingReportingOverflow(input.amount)
            guard !next.overflow else { throw ProtectedVaultFundingPlanError.inputTotalOverflow }
            return next.partialValue
        }
        let required = depositSompi.addingReportingOverflow(feeSompi)
        guard !required.overflow, inputTotalSompi >= required.partialValue else {
            throw ProtectedVaultFundingPlanError.insufficientInput
        }
        self.inputs = inputs
        self.depositSompi = depositSompi
        self.feeSompi = feeSompi
        self.inputTotalSompi = inputTotalSompi
        self.changeSompi = inputTotalSompi - required.partialValue
    }

    init(vault: ProtectedVault, inputs: [WalletUTXO], feeSompi: UInt64) throws {
        guard !inputs.isEmpty else {
            throw ProtectedVaultFundingPlanError.noInputs
        }
        guard inputs.count <= UTXOCoinControlStore.maximumSelectedUTXOs else {
            throw ProtectedVaultFundingPlanError.tooManyInputs
        }
        guard Set(inputs.map(\.id)).count == inputs.count else {
            throw ProtectedVaultFundingPlanError.duplicateInput
        }
        guard feeSompi > 0 else {
            throw ProtectedVaultFundingPlanError.invalidFee
        }

        var inputTotalSompi: UInt64 = 0
        for input in inputs {
            let addition = inputTotalSompi.addingReportingOverflow(input.amount)
            guard !addition.overflow else {
                throw ProtectedVaultFundingPlanError.inputTotalOverflow
            }
            inputTotalSompi = addition.partialValue
        }

        let depositSompi: UInt64
        if vault.usesSendMaxFunding {
            guard inputTotalSompi > feeSompi else {
                throw ProtectedVaultFundingPlanError.insufficientInput
            }
            depositSompi = inputTotalSompi - feeSompi
        } else {
            var sourceAmount = vault.amount
            var scaledAmount = Decimal()
            var roundedAmount = Decimal()
            NSDecimalMultiplyByPowerOf10(&scaledAmount, &sourceAmount, 8, .plain)
            NSDecimalRound(&roundedAmount, &scaledAmount, 0, .plain)

            guard scaledAmount == roundedAmount,
                  roundedAmount > 0,
                  roundedAmount <= Decimal(UInt64.max)
            else {
                throw ProtectedVaultFundingPlanError.invalidDepositAmount
            }

            depositSompi = NSDecimalNumber(decimal: roundedAmount).uint64Value
        }

        let required = depositSompi.addingReportingOverflow(feeSompi)
        guard !required.overflow, inputTotalSompi >= required.partialValue else {
            throw ProtectedVaultFundingPlanError.insufficientInput
        }

        self.inputs = inputs
        self.depositSompi = depositSompi
        self.feeSompi = feeSompi
        self.inputTotalSompi = inputTotalSompi
        self.changeSompi = inputTotalSompi - required.partialValue
    }
}

enum ProtectedVaultFundingPlanError: LocalizedError, Equatable {
    case noInputs
    case tooManyInputs
    case duplicateInput
    case invalidFee
    case invalidDepositAmount
    case inputTotalOverflow
    case insufficientInput

    var errorDescription: String? {
        switch self {
        case .noInputs:
            return "Select at least one funding UTXO."
        case .tooManyInputs:
            return "A funding transaction can use at most 8 selected UTXOs."
        case .duplicateInput:
            return "The funding selection contains a duplicate UTXO."
        case .invalidFee:
            return "The funding fee must be greater than zero."
        case .invalidDepositAmount:
            return "The vault deposit must be a positive amount with no more than 8 decimal places."
        case .inputTotalOverflow:
            return "The selected UTXO total is too large."
        case .insufficientInput:
            return "The selected UTXOs cannot cover the vault deposit and fee."
        }
    }
}

struct ProtectedVaultFundingSelectionSession: Equatable {
    private(set) var profileID: UUID?

    mutating func begin(profileID: UUID) -> Bool {
        guard self.profileID != profileID else { return false }
        self.profileID = profileID
        return true
    }
}

struct VerifiedProtectedVaultFunding: Equatable {
    let depositSompi: UInt64
    let feeSompi: UInt64
    let changeSompi: UInt64
    let inputCount: Int
    let selectedOutpoints: [String]
    let selectedInputsMatchDecodedPSKB: Bool
    let vaultDepositMatches: Bool
    let changeOutputsMatchWallet: Bool
    let feeMatchesInputOutputTotals: Bool
}

enum ProtectedVaultFundingVerificationError: LocalizedError, Equatable {
    case inputCountMismatch
    case missingInputOutpoint
    case inputOutpointMismatch
    case missingOutputs
    case invalidOutput
    case depositMismatch
    case unknownOutput
    case invalidFeeArithmetic
    case exactFeeMismatch
    case changeAddressUnavailable
    case changeMismatch
    case missingCovenantBinding

    var errorDescription: String? {
        switch self {
        case .inputCountMismatch:
            return "The built transaction input count does not match the selected UTXOs."
        case .missingInputOutpoint:
            return "The built transaction contains an input without a valid outpoint."
        case .inputOutpointMismatch:
            return "The built transaction inputs do not exactly match the selected UTXOs."
        case .missingOutputs:
            return "The built transaction contains no outputs."
        case .invalidOutput:
            return "The built transaction contains an invalid output."
        case .depositMismatch:
            return "The built transaction does not contain exactly one matching vault deposit."
        case .unknownOutput:
            return "The built transaction contains an unknown output."
        case .invalidFeeArithmetic:
            return "The built transaction fee arithmetic is invalid."
        case .exactFeeMismatch:
            return "The fee encoded in the transaction does not match the custom fee you entered."
        case .changeAddressUnavailable:
            return "No unused wallet change address is available."
        case .changeMismatch:
            return "The built transaction change does not match the expected unused wallet change address."
        case .missingCovenantBinding:
            return "The vault deposit is missing its required consensus covenant binding."
        }
    }
}

enum ProtectedVaultFundingVerifier {
    static func verify(
        summary: PSKTSummary,
        plan: ProtectedVaultFundingPlan,
        vaultAddress: String,
        expectedChangeAddress: String?,
        requiresExactFee: Bool
    ) throws -> VerifiedProtectedVaultFunding {
        guard let inputs = summary.inputs,
              inputs.count == plan.inputs.count,
              summary.inputCount == nil || summary.inputCount == inputs.count
        else {
            throw ProtectedVaultFundingVerificationError.inputCountMismatch
        }

        let selectedOutpoints = Set(plan.inputs.map {
            "\($0.txID.lowercased()):\($0.index)"
        })
        let builtOutpoints = Set(try inputs.map { input -> String in
            guard let txID = input.txID?.lowercased(), let index = input.index else {
                throw ProtectedVaultFundingVerificationError.missingInputOutpoint
            }
            return "\(txID):\(index)"
        })
        guard builtOutpoints == selectedOutpoints else {
            throw ProtectedVaultFundingVerificationError.inputOutpointMismatch
        }

        guard let outputs = summary.outputs, !outputs.isEmpty,
              summary.outputCount == nil || summary.outputCount == outputs.count
        else {
            throw ProtectedVaultFundingVerificationError.missingOutputs
        }

        let normalizedVaultAddress = normalize(vaultAddress)
        let normalizedChangeAddress = expectedChangeAddress.map(normalize)
        var depositMatches = 0
        var changeMatches = 0

        for output in outputs {
            guard let address = output.address.map(normalize),
                  let amount = output.amountSompi,
                  amount > 0
            else {
                throw ProtectedVaultFundingVerificationError.invalidOutput
            }

            if address == normalizedVaultAddress && amount == plan.depositSompi {
                guard summary.transactionVersion == 1,
                      output.covenantAuthorizingInput == 0,
                      output.covenantID?.count == 64,
                      output.covenantID?.allSatisfy(\.isHexDigit) == true
                else {
                    throw ProtectedVaultFundingVerificationError.missingCovenantBinding
                }
                depositMatches += 1
            } else if let normalizedChangeAddress,
                      address == normalizedChangeAddress {
                guard output.covenantAuthorizingInput == nil,
                      output.covenantID == nil else {
                    throw ProtectedVaultFundingVerificationError.unknownOutput
                }
                changeMatches += 1
            } else {
                throw ProtectedVaultFundingVerificationError.unknownOutput
            }
        }

        guard depositMatches == 1 else {
            throw ProtectedVaultFundingVerificationError.depositMismatch
        }

        guard let totalInput = summary.totalInputSompi,
              let totalOutput = summary.totalOutputSompi,
              let fee = summary.feeSompi,
              totalInput == plan.inputTotalSompi,
              totalInput >= totalOutput,
              totalInput - totalOutput == fee
        else {
            throw ProtectedVaultFundingVerificationError.invalidFeeArithmetic
        }

        if requiresExactFee && fee != plan.feeSompi {
            throw ProtectedVaultFundingVerificationError.exactFeeMismatch
        }

        let remainder = totalInput.subtractingReportingOverflow(plan.depositSompi)
        guard !remainder.overflow else {
            throw ProtectedVaultFundingVerificationError.invalidFeeArithmetic
        }
        let change = remainder.partialValue.subtractingReportingOverflow(fee)
        guard !change.overflow else {
            throw ProtectedVaultFundingVerificationError.invalidFeeArithmetic
        }

        if change.partialValue > 0 {
            guard expectedChangeAddress != nil else {
                throw ProtectedVaultFundingVerificationError.changeAddressUnavailable
            }
            guard changeMatches == 1,
                  outputs.contains(where: {
                      $0.address.map(normalize) == normalizedChangeAddress
                          && $0.amountSompi == change.partialValue
                  })
            else {
                throw ProtectedVaultFundingVerificationError.changeMismatch
            }
        } else if changeMatches != 0 {
            throw ProtectedVaultFundingVerificationError.changeMismatch
        }

        return VerifiedProtectedVaultFunding(
            depositSompi: plan.depositSompi,
            feeSompi: fee,
            changeSompi: change.partialValue,
            inputCount: inputs.count,
            selectedOutpoints: plan.inputs.map { "\($0.txID):\($0.index)" },
            selectedInputsMatchDecodedPSKB: true,
            vaultDepositMatches: true,
            changeOutputsMatchWallet: true,
            feeMatchesInputOutputTotals: true
        )
    }

    private static func normalize(_ address: String) -> String {
        address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

enum SignedProtectedVaultFundingVerificationError: LocalizedError, Equatable {
    case transactionChanged
    case missingSignatures

    var errorDescription: String? {
        switch self {
        case .transactionChanged:
            return "The returned signed transaction does not match the verified unsigned funding transaction."
        case .missingSignatures:
            return "The returned transaction is missing a required M5 signature."
        }
    }
}

/// Shared proof of the exact single-input protected withdrawal shown in both reviews.
enum ProtectedVaultWithdrawalVerifier {
    static func verify(summary: PSKTSummary, source: WalletUTXO, destination: String,
                       feeSompi: UInt64, currentDAA: UInt64? = nil, delayDAA: UInt64? = nil) throws {
        guard feeSompi < source.amount,
              summary.transactionVersion == 1,
              summary.inputCount == 1, summary.outputCount == 1,
              summary.inputs?.count == 1, summary.outputs?.count == 1,
              summary.totalInputSompi == source.amount,
              summary.totalOutputSompi == source.amount - feeSompi,
              summary.feeSompi == feeSompi,
              summary.inputs?.first?.txID?.caseInsensitiveCompare(source.txID) == .orderedSame,
              summary.inputs?.first?.index == source.index,
              summary.outputs?.first?.address?.caseInsensitiveCompare(destination) == .orderedSame,
              summary.outputs?.first?.amountSompi == source.amount - feeSompi,
              summary.outputs?.first?.covenantID?.lowercased() == source.covenantID?.lowercased() else {
            throw KasSignerEngine.EngineError.javascript("Vault transaction does not match its source, destination, fee, or covenant binding.")
        }
        if let delayDAA {
            guard let currentDAA,
                  CovenantDAAMaturity.pendingIsSpendable(currentDAA: currentDAA, blockDAA: source.blockDAAScore, delayDAA: delayDAA) else {
                throw KasSignerEngine.EngineError.javascript("The security delay is still active on the node.")
            }
        }
    }
}

enum SignedProtectedVaultFundingVerifier {
    static func verifyTransactionContents(unsigned: PSKTSummary, signed: PSKTSummary) throws {
        guard unsigned.totalInputSompi == signed.totalInputSompi,
              unsigned.transactionVersion == signed.transactionVersion,
              unsigned.lockTime == signed.lockTime,
              unsigned.totalOutputSompi == signed.totalOutputSompi,
              unsigned.feeSompi == signed.feeSompi,
              unsigned.inputCount == signed.inputCount,
              unsigned.outputCount == signed.outputCount,
              transactionInputs(unsigned.inputs) == transactionInputs(signed.inputs),
              transactionOutputs(unsigned.outputs) == transactionOutputs(signed.outputs)
        else {
            throw SignedProtectedVaultFundingVerificationError.transactionChanged
        }

    }

    static func verify(unsigned: PSKTSummary, signed: PSKTSummary) throws {
        try verifyTransactionContents(unsigned: unsigned, signed: signed)
        guard signed.finalizeReady == true,
              signed.inputs?.allSatisfy({ ($0.signaturesPresent ?? 0) >= 1 }) == true
        else {
            throw SignedProtectedVaultFundingVerificationError.missingSignatures
        }
    }

    private static func transactionInputs(
        _ inputs: [PSKTSummaryInput]?
    ) -> [String]? {
        inputs?.map { input in
            let txID = input.txID?.lowercased() ?? ""
            let index = input.index.map { String($0) } ?? ""
            let sequence = input.sequence.map { String($0) } ?? ""
            let amount = input.amountSompi.map { String($0) } ?? ""
            let script = input.scriptHex?.lowercased() ?? ""
            let redeem = input.redeemScriptHex?.lowercased() ?? ""
            return [txID, index, sequence, amount, script, redeem].joined(separator: ":")
        }
    }

    private static func transactionOutputs(
        _ outputs: [PSKTSummaryOutput]?
    ) -> [String]? {
        outputs?.map {
            [
                $0.amountSompi.map(String.init) ?? "",
                $0.scriptHex?.lowercased() ?? "",
                $0.address?.lowercased() ?? "",
                $0.covenantAuthorizingInput.map(String.init) ?? "",
                $0.covenantID?.lowercased() ?? ""
            ].joined(separator: ":")
        }
    }
}

/// A UTXO observed at a protected-vault stage. A covenant tag makes an output
/// a candidate; the PSKB builder and verifier still validate its exact binding.
/// Spending eligibility for positive live node evidence is independent of
/// historical reconciliation. Absence never establishes a terminal spend.
enum VaultLiveOutputVerifier {
    static func verified(_ outputs: [WalletUTXO], script: [UInt8]) throws -> [WalletUTXO] {
        guard script.count == 35, script.prefix(2) == [0xaa, 0x20], script.last == 0x87,
              Set(outputs.map { $0.id.lowercased() }).count == outputs.count else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        return outputs.filter { output in
            ExternalVaultDiscoveryClient.validID(output.txID) && output.amount > 0
                && output.scriptPublicKey == script
                && output.covenantID.map(ExternalVaultDiscoveryClient.validID) == true
        }
    }

    static func timeLocked(_ outputs: [WalletUTXO], draft: TimeLockedVaultSetupDraft, script: [UInt8]) throws -> WalletUTXO? {
        guard let funding = draft.fundingTransactionID, let amount = draft.amountSompi,
              let covenant = draft.covenantID else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let matches = try verified(outputs, script: script).filter {
            $0.txID.caseInsensitiveCompare(funding) == .orderedSame
                && (draft.fundingOutputIndex == nil || $0.index == draft.fundingOutputIndex)
                && $0.amount == amount && $0.covenantID?.caseInsensitiveCompare(covenant) == .orderedSame
        }
        guard matches.count <= 1 else { throw ExternalVaultDiscoveryError.incompleteHistory }
        return matches.first
    }

    static func unchanged(_ current: WalletUTXO, reviewed: WalletUTXO) -> Bool {
        current.id.caseInsensitiveCompare(reviewed.id) == .orderedSame
            && current.amount == reviewed.amount && current.scriptPublicKey == reviewed.scriptPublicKey
            && current.covenantID?.lowercased() == reviewed.covenantID?.lowercased()
    }
}

struct ProtectedVaultStageOutput: Identifiable, Equatable {
    enum Classification: Equatable {
        case covenantTagged
        case unsupportedDeposit
    }

    let utxo: WalletUTXO

    var id: String { utxo.id.lowercased() }

    var classification: Classification {
        guard let covenantID = utxo.covenantID,
              covenantID.count == 64,
              covenantID.allSatisfy(\.isHexDigit) else {
            return .unsupportedDeposit
        }
        return .covenantTagged
    }

    var isCovenantTagged: Bool { classification == .covenantTagged }

    func canCoverFee(_ feeSompi: UInt64) -> Bool {
        isCovenantTagged && utxo.amount > feeSompi
    }

    static func classify(_ utxos: [WalletUTXO]) -> [ProtectedVaultStageOutput] {
        utxos.map { ProtectedVaultStageOutput(utxo: $0) }
    }
}

/// List, detail and post-broadcast callers share the same work. Cancelling a
/// caller does not cancel another caller's refresh; changing nodes supersedes it.
@MainActor
final class VaultRefreshCoordinator {
    enum Key: Hashable { case vault(UUID), timeLocked(UUID), account(UUID) }
    struct Context: Equatable {
        let network: String
        let node: NSDictionary
        init(network: String, node: [String: Any]) { self.network = network; self.node = NSDictionary(dictionary: node) }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.network == rhs.network && lhs.node.isEqual(rhs.node) }
    }
    private struct Job {
        let token: UUID
        let context: Context
        let task: Task<[WalletUTXO], Error>
    }
    private var jobs: [Key: Job] = [:]

    /// Wait for any pre-submit proof, then start a fresh check.
    func runFresh(key: Key, context: Context,
                  operation: @escaping @MainActor () async throws -> [WalletUTXO]) async throws -> [WalletUTXO] {
        return try await run(key: key, context: context, fresh: true, operation: operation)
    }

    func run(key: Key, context: Context, fresh: Bool = false,
             operation: @escaping @MainActor () async throws -> [WalletUTXO]) async throws -> [WalletUTXO] {
        if fresh {
            if let job = jobs[key], job.context == context { _ = try? await job.task.value }
            try Task.checkCancellation()
        }
        if let job = jobs[key], job.context == context { return try await job.task.value }
        jobs[key]?.task.cancel()
        let token = UUID()
        let task = Task { @MainActor in
            defer { if self.jobs[key]?.token == token { self.jobs[key] = nil } }
            try Task.checkCancellation()
            let result = try await operation()
            try Task.checkCancellation()
            return result
        }
        jobs[key] = Job(token: token, context: context, task: task)
        return try await task.value
    }
}

@MainActor
final class ProtectedVaultStore: ObservableObject {
    private let refreshCoordinator = VaultRefreshCoordinator()
    @Published private(set) var vaults: [ProtectedVault] = []
    @Published private(set) var setupDrafts: [ProtectedVaultSetupDraft] = []
    @Published private(set) var timeLockedSetupDrafts: [TimeLockedVaultSetupDraft] = []
    @Published private(set) var storageError: String?
    @Published private(set) var canRetryStorage = false
    private var failedWriteStates: [Data] = []
    private var failedWriteHadFile = false
    private var lastKnownDiskState: Data?
    private var startupReadPending = false
    private var fundingSubmissions = Set<UUID>()
    @Published private(set) var refreshStates: [UUID: ProtectedVaultRefreshState] = [:]
    @Published private(set) var postBroadcastVerificationTokens: [UUID: UUID] = [:]

    func beginPostBroadcastVerification(id: UUID) -> UUID {
        let token = UUID()
        postBroadcastVerificationTokens[id] = token
        return token
    }

    func verifyAfterBroadcast(id: UUID, token: UUID, type: VaultArchiveRecordType = .protected, context: VaultRefreshCoordinator.Context,
                              engine: KasSignerEngine, preferences: AppPreferences,
                              isCurrentAccount: @escaping @MainActor () -> Bool) async {
        defer {
            if postBroadcastVerificationTokens[id] == token { postBroadcastVerificationTokens[id] = nil }
        }
        do {
            try await VaultPostBroadcastVerification.run(isCurrent: {
                self.postBroadcastVerificationTokens[id] == token && isCurrentAccount()
                    && context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
            }) {
                switch type {
                case .protected:
                    _ = try await self.refreshCoordinator.runFresh(key: .vault(id), context: context) {
                        guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                              isCurrentAccount(), self.postBroadcastVerificationTokens[id] == token else { throw CancellationError() }
                        return try await self.performProtectedVaultRefresh(id: id, engine: engine, preferences: preferences)
                    }
                case .timeLocked:
                    _ = try await self.refreshTimeLockedOnChain(id: id, engine: engine, preferences: preferences,
                        fresh: true, isCurrent: {
                            self.postBroadcastVerificationTokens[id] == token && isCurrentAccount()
                                && context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
                        })
                }
            }
        } catch {
            // The normal verifier retains its precise failure. A receipt alone never marks data verified.
        }
    }

    private let protectedFileName = "protected-vault-state.json"
    private let storageKey = "kassigner.protectedVaults.v1"
    private let setupDraftStorageKey = "kassigner.protectedVaultSetupDrafts.v1"
    private let lastOpenedStorageKey = "kassigner.protectedVaultLastOpened.v1"
    private let defaults: UserDefaults
    private let protectedStorage: ProtectedWalletStorage
    @Published private(set) var lastOpenedAtByItemKey: [String: Date] = [:]
    private var walletFingerprintsByProfileID: [String: String] = [:]
    private var refreshStatesByVaultID: [String: ProtectedVaultRefreshState] = [:]
    private var historyBodiesByProfileID: [String: [VaultHistoryBody]] = [:]

    init(defaults: UserDefaults = .standard,
         protectedStorage: ProtectedWalletStorage = .shared) {
        self.defaults = defaults
        self.protectedStorage = protectedStorage
        load()
    }

    private static func fingerprint(for profile: WalletProfile) -> String {
        profile.stableIdentity
    }

    @discardableResult
    func registerWallet(_ profile: WalletProfile) -> Bool {
        let key = profile.id.uuidString
        let fingerprint = Self.fingerprint(for: profile)
        if walletFingerprintsByProfileID[key] == fingerprint { return true }
        return commit {
            walletFingerprintsByProfileID[key] = fingerprint
        }
    }

    @discardableResult
    func reassociateVaults(to profile: WalletProfile) -> Bool {
        let fingerprint = Self.fingerprint(for: profile)
        let oldIDs = Set(walletFingerprintsByProfileID.compactMap { key, value in
            value == fingerprint && key != profile.id.uuidString ? UUID(uuidString: key) : nil
        })
        guard !oldIDs.isEmpty else { return registerWallet(profile) }
        var reassociatedHistory = historyBodiesByProfileID[profile.id.uuidString] ?? []
        do {
            for id in oldIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
                reassociatedHistory = try VaultHistoryBody.merge(reassociatedHistory, historyBodiesByProfileID[id.uuidString] ?? [])
            }
        } catch { return false }
        return commit {
            historyBodiesByProfileID[profile.id.uuidString] = reassociatedHistory

            vaults = vaults.map { vault in
                guard oldIDs.contains(vault.profileID) else { return vault }
                return vault.reassociated(to: profile.id)
            }
            setupDrafts = setupDrafts.map { draft in
                guard oldIDs.contains(draft.profileID) else { return draft }
                return draft.reassociated(to: profile.id)
            }
            timeLockedSetupDrafts = timeLockedSetupDrafts.map { draft in
                guard oldIDs.contains(draft.profileID) else { return draft }
                return draft.reassociated(to: profile.id)
            }
            walletFingerprintsByProfileID[profile.id.uuidString] = fingerprint
            for oldID in oldIDs {
                walletFingerprintsByProfileID.removeValue(forKey: oldID.uuidString)
            }
        }
    }

    func recoverLegacyOrphanedVaults(to profile: WalletProfile,
                                     knownProfileIDs: Set<UUID>,
                                     engine: KasSignerEngine) async throws -> Int {
        guard storageError == nil else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "Vault storage is unavailable.")
        }
        var matchedVaultIDs = Set<UUID>()
        for vault in vaults where !knownProfileIDs.contains(vault.profileID)
            && walletFingerprintsByProfileID[vault.profileID.uuidString] == nil {
            guard let index = vault.ownerDerivationIndex, index >= 0,
                  !vault.approvedAddresses.isEmpty,
                  let recovery = vault.recoveryAddress,
                  let path = vault.recoveryPath,
                  let owner = vault.ownerPublicKey,
                  let script = vault.redeemScriptHex,
                  let address = vault.vaultAddress,
                  (0...365).contains(vault.delayDays),
                  (0...23).contains(vault.delayHours),
                  (0...59).contains(vault.delayMinutes) else { continue }
            let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
            guard minutes > 0,
                  let derived = try? await engine.deriveProtectedVault(
                    profile: profile, receiveIndex: index,
                    approvedAddresses: vault.approvedAddresses,
                    recoveryAddress: recovery,
                    emergencyAnytime: path == .emergencyAnytime,
                    delayDAA: UInt64(minutes) * 600,
                    scriptVersion: vault.effectiveScriptVersion
                  ),
                  derived.ownerPublicKey.caseInsensitiveCompare(owner) == .orderedSame,
                  derived.redeemScriptHex.caseInsensitiveCompare(script) == .orderedSame,
                  derived.vaultAddress.caseInsensitiveCompare(address) == .orderedSame
            else { continue }
            matchedVaultIDs.insert(vault.id)
        }
        guard !matchedVaultIDs.isEmpty else { return 0 }
        let count = matchedVaultIDs.count
        guard commit({
            vaults = vaults.map { matchedVaultIDs.contains($0.id)
                ? $0.reassociated(to: profile.id) : $0 }
            walletFingerprintsByProfileID[profile.id.uuidString] = Self.fingerprint(for: profile)
        }) else {
            throw KasSignerEngine.EngineError.javascript("Recovered vault records could not be saved.")
        }
        return count
    }

    func historyBodies(for profileID: UUID) -> [VaultHistoryBody] {
        historyBodiesByProfileID[profileID.uuidString] ?? []
    }

    private func saveHistoryBody(_ entry: VaultHistoryBody, profileID: UUID) throws {
        let previous = historyBodies(for: profileID)
        // Tx IDs exclude witnesses. A legitimate retry may have another valid
        // signature for the same transaction; retain the first authenticated
        // complete body instead of blocking the retry or overwriting history.
        if previous.contains(where: { $0.transactionID == entry.transactionID }) { return }
        let merged = try VaultHistoryBody.merge(previous, [entry])
        guard merged != previous else { return }
        guard commit({ historyBodiesByProfileID[profileID.uuidString] = merged }) else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "The vault transaction history could not be saved. Retry protected storage before broadcasting.")
        }
    }

    /// Persist before broadcasting so even a later indexer/node outage cannot
    /// lose the exact public body. Saved bodies never close a vault by themselves.
    func rememberSignedVaultTransaction(_ wire: String, profileID: UUID, engine: KasSignerEngine) async throws {
        guard storageError == nil || retryStorage() else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "Vault storage is unavailable.")
        }
        let entry = try await engine.finalizedVaultHistoryBody(wire)
        let body = try await engine.verifyVaultHistoryBody(entry.body, transactionID: entry.transactionID)
        try saveHistoryBody(.init(transactionID: entry.transactionID.lowercased(), body: body), profileID: profileID)
    }

    func fundingAttempt(id: UUID, type: VaultArchiveRecordType) -> VaultFundingAttempt? {
        switch type {
        case .protected: return vaults.first { $0.id == id }?.fundingAttempt
        case .timeLocked: return timeLockedSetupDraft(id: id)?.fundingAttempt
        }
    }

    /// Atomically journal the signed body and the exact funding outpoint before
    /// any network submission. This is an intent, not proof of acceptance.
    func stageFundingBroadcast(id: UUID, type: VaultArchiveRecordType, signed: String,
                               network: KaspaNetwork, amount: UInt64, fee: UInt64,
                               engine: KasSignerEngine) async throws -> VaultFundingAttempt {
        guard storageError == nil || retryStorage() else { throw fundingStorageFailure() }
        let vault = vaults.first { $0.id == id }
        let time = timeLockedSetupDraft(id: id)
        let profileID: UUID
        let address: String
        switch type {
        case .protected:
            guard let vault, let target = vault.vaultAddress,
                  vault.status == .localDraft || vault.status == .fundingBroadcast,
                  Decimal(amount) == vault.amount * 100_000_000 else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
            profileID = vault.profileID; address = target
        case .timeLocked:
            guard let time, let target = time.vaultAddress, time.redeemScriptHex != nil,
                  time.nonceHex != nil, time.locktimeDAA != nil, time.ownerDerivationIndex != nil else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
            profileID = time.profileID; address = target
        }
        guard address.hasPrefix(network.addressPrefix), signed.utf8.count <= 20_000_000 else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        try await engine.verifyStandardPSKBSignatures(signed)
        let history = try await engine.finalizedVaultHistoryBody(signed)
        let body = try await engine.verifyVaultHistoryBody(history.body, transactionID: history.transactionID)
        let summary = try await engine.summarizePSKB(signed, network: network)
        let matches = (summary.outputs ?? []).enumerated().filter {
            $0.element.address?.caseInsensitiveCompare(address) == .orderedSame && $0.element.amountSompi == amount
        }
        guard summary.feeSompi == fee, fee > 0, matches.count == 1,
              let output = matches.first, output.element.covenantAuthorizingInput == 0,
              let covenant = output.element.covenantID, ExternalVaultDiscoveryClient.validID(covenant),
              let outputIndex = UInt32(exactly: output.offset) else {
            throw KasSignerEngine.EngineError.javascript("The signed funding output does not match the vault review.")
        }
        switch type {
        case .protected: guard vaults.first(where: { $0.id == id }) == vault else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        case .timeLocked: guard timeLockedSetupDraft(id: id) == time else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        }
        if let prior = fundingAttempt(id: id, type: type) {
            guard prior.transactionID == history.transactionID, prior.network == network.rawValue,
                  prior.vaultAddress == address, prior.amountSompi == amount, prior.feeSompi == fee,
                  prior.outputIndex == outputIndex, prior.covenantID == covenant else {
                throw KasSignerEngine.EngineError.javascript("A funding attempt is already saved. Resolve or rebroadcast that exact transaction from Vault Status.")
            }
            return prior
        }
        let previousID = type == .protected ? vault?.fundingTransactionID : time?.fundingTransactionID
        guard previousID == nil else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        let attempt = VaultFundingAttempt(transactionID: history.transactionID, signedPSKB: signed,
            network: network.rawValue, vaultAddress: address, outputIndex: outputIndex,
            amountSompi: amount, feeSompi: fee, covenantID: covenant)
        var histories = historyBodies(for: profileID)
        if !histories.contains(where: { $0.transactionID == history.transactionID }) {
            histories = try VaultHistoryBody.merge(histories, [.init(transactionID: history.transactionID, body: body)])
        }
        guard commit({
            historyBodiesByProfileID[profileID.uuidString] = histories
            switch type {
            case .protected:
                if let index = vaults.firstIndex(where: { $0.id == id }), let vault {
                    var updated = replacing(vault, status: .fundingBroadcast, fundingTransactionID: attempt.transactionID,
                        fundedAt: vault.fundedAt, lockedSompi: vault.lockedSompi,
                        fundingOutpoints: vault.fundingOutpoints, covenantIDs: vault.covenantIDs)
                    updated.fundingAttempt = attempt
                    vaults[index] = updated
                    setupDrafts.removeAll { $0.id == id }
                }
            case .timeLocked:
                if let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == id }) {
                    timeLockedSetupDrafts[index].fundingAttempt = attempt
                    timeLockedSetupDrafts[index].fundingTransactionID = attempt.transactionID
                    timeLockedSetupDrafts[index].fundingOutputIndex = attempt.outputIndex
                    timeLockedSetupDrafts[index].amountSompi = amount
                    timeLockedSetupDrafts[index].covenantID = covenant
                    timeLockedSetupDrafts[index].step = .funded
                }
            }
        }) else { throw fundingStorageFailure() }
        return attempt
    }

    private func fundingStorageFailure() -> KasSignerEngine.EngineError {
        .javascript(storageError ?? "The funding attempt could not be saved. No new submission was made.")
    }

    private func acknowledgeFunding(id: UUID, type: VaultArchiveRecordType, transactionID: String) {
        _ = commit {
            switch type {
            case .protected:
                if let index = vaults.firstIndex(where: { $0.id == id }), vaults[index].fundingAttempt?.transactionID == transactionID {
                    vaults[index].fundingAttempt?.acknowledged = true
                }
            case .timeLocked:
                if let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == id }), timeLockedSetupDrafts[index].fundingAttempt?.transactionID == transactionID {
                    timeLockedSetupDrafts[index].fundingAttempt?.acknowledged = true
                }
            }
        }
    }

    /// Retry only the durable signed transaction. Positive live funding evidence
    /// completes recovery without resubmission; changed inputs never authorize a replacement.
    func submitFundingBroadcast(id: UUID, type: VaultArchiveRecordType, profile: WalletProfile,
                                network: KaspaNetwork, engine: KasSignerEngine, node: [String: Any],
                                verifyContext: () throws -> Void,
                                services: VaultFundingBroadcastServices? = nil) async throws -> String {
        guard !fundingSubmissions.contains(id) else {
            throw KasSignerEngine.EngineError.javascript("This funding transaction is already being submitted.")
        }
        fundingSubmissions.insert(id)
        defer { fundingSubmissions.remove(id) }
        guard storageError == nil || retryStorage() else { throw fundingStorageFailure() }
        guard let attempt = fundingAttempt(id: id, type: type), attempt.network == network.rawValue,
              profile.network == network.rawValue,
              (type == .protected ? vaults.first(where: { $0.id == id })?.profileID : timeLockedSetupDraft(id: id)?.profileID) == profile.id,
              (type == .protected ? vaults.first(where: { $0.id == id })?.vaultAddress : timeLockedSetupDraft(id: id)?.vaultAddress) == attempt.vaultAddress,
              (type == .protected ? vaults.first(where: { $0.id == id })?.fundingTransactionID : timeLockedSetupDraft(id: id)?.fundingTransactionID) == attempt.transactionID else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        try verifyContext()
        try await engine.verifyStandardPSKBSignatures(attempt.signedPSKB)
        let body = try await engine.finalizedVaultHistoryBody(attempt.signedPSKB)
        guard body.transactionID == attempt.transactionID else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        let io = services ?? VaultFundingBroadcastServices(
            outputs: { try await engine.syncAddress($0, nodeConfiguration: node).utxos },
            inputs: { try await engine.syncWallet(profile, nodeConfiguration: node).utxos },
            submit: { try await engine.broadcastSignedPSKB($0, nodeConfiguration: node) })
        let summary = try await engine.summarizePSKB(attempt.signedPSKB, network: network)
        guard let signedOutputs = summary.outputs, signedOutputs.indices.contains(Int(attempt.outputIndex)),
              summary.feeSompi == attempt.feeSompi,
              signedOutputs[Int(attempt.outputIndex)].address == attempt.vaultAddress,
              signedOutputs[Int(attempt.outputIndex)].amountSompi == attempt.amountSompi,
              signedOutputs[Int(attempt.outputIndex)].covenantID == attempt.covenantID,
              signedOutputs[Int(attempt.outputIndex)].covenantAuthorizingInput == 0,
              let outputScript = signedOutputs[Int(attempt.outputIndex)].scriptHex?.lowercased() else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        let outputs = try await io.outputs(attempt.vaultAddress)
        try verifyContext()
        if outputs.contains(where: {
            $0.txID.caseInsensitiveCompare(attempt.transactionID) == .orderedSame && $0.index == attempt.outputIndex
                && $0.amount == attempt.amountSompi && $0.covenantID?.lowercased() == attempt.covenantID.lowercased()
                && ($0.scriptPublicKey.map { String(format: "%02x", $0) }.joined() == outputScript
                    || "0000" + $0.scriptPublicKey.map { String(format: "%02x", $0) }.joined() == outputScript)
        }) {
            acknowledgeFunding(id: id, type: type, transactionID: attempt.transactionID)
            return attempt.transactionID
        }
        let inputs = try await io.inputs()
        guard let signedInputs = summary.inputs, !signedInputs.isEmpty,
              signedInputs.allSatisfy({ signed in inputs.contains { current in
                  let hex = current.scriptPublicKey.map { String(format: "%02x", $0) }.joined()
                  return current.txID.caseInsensitiveCompare(signed.txID ?? "") == .orderedSame
                      && current.index == signed.index && current.amount == signed.amountSompi
                      && (signed.scriptHex?.lowercased() == hex || signed.scriptHex?.lowercased() == "0000" + hex)
                      && current.covenantID?.lowercased() == signed.covenantID?.lowercased()
              } }) else {
            throw KasSignerEngine.EngineError.javascript("Funding outcome is unconfirmed. Its inputs changed; refresh Vault Status. Saved transaction: \(attempt.transactionID)")
        }
        try Task.checkCancellation()
        try verifyContext()
        guard fundingAttempt(id: id, type: type) == attempt, storageError == nil else { throw fundingStorageFailure() }
        let returned: String
        do { returned = try await io.submit(attempt.signedPSKB).lowercased() }
        catch {
            throw KasSignerEngine.EngineError.javascript("Funding submission could not be confirmed. Refresh or retry the saved transaction from Vault Status. Transaction: \(attempt.transactionID)")
        }
        guard returned == attempt.transactionID else {
            throw KasSignerEngine.EngineError.javascript("The node returned an unexpected transaction ID. The saved funding attempt was retained for verification.")
        }
        acknowledgeFunding(id: id, type: type, transactionID: attempt.transactionID)
        return attempt.transactionID
    }

    private func validateFundingAttempt(_ attempt: VaultFundingAttempt?, address: String?, fundingID: String?,
                                        network: String, engine: KasSignerEngine) async throws {
        guard let attempt else { return }
        guard attempt.network == network, attempt.vaultAddress == address, attempt.transactionID == fundingID,
              attempt.signedPSKB.utf8.count <= 20_000_000,
              let selectedNetwork = KaspaNetwork(rawValue: network) else { throw VaultRecoveryMerge.conflict() }
        try await engine.verifyStandardPSKBSignatures(attempt.signedPSKB)
        let body = try await engine.finalizedVaultHistoryBody(attempt.signedPSKB)
        let summary = try await engine.summarizePSKB(attempt.signedPSKB, network: selectedNetwork)
        guard body.transactionID == attempt.transactionID, let outputs = summary.outputs,
              outputs.indices.contains(Int(attempt.outputIndex)) else { throw VaultRecoveryMerge.conflict() }
        let output = outputs[Int(attempt.outputIndex)]
        guard output.address == address, output.amountSompi == attempt.amountSompi,
              output.covenantID == attempt.covenantID, output.covenantAuthorizingInput == 0,
              summary.feeSompi == attempt.feeSompi else { throw VaultRecoveryMerge.conflict() }
    }

    private func cachedHistoryBody(id: String, profileID: UUID, engine: KasSignerEngine) async throws -> String? {
        guard let entry = historyBodies(for: profileID).first(where: { $0.transactionID.caseInsensitiveCompare(id) == .orderedSame }) else { return nil }
        return try await engine.verifyVaultHistoryBody(entry.body, transactionID: id)
    }

    private func fetchAndSaveHistoryBody(id: String, blocks: [String], profileID: UUID,
                                         engine: KasSignerEngine, node: [String: Any]) async throws -> String {
        let fetched = try await engine.fetchVaultHistoryBody(id: id, blocks: blocks, nodeConfiguration: node)
        let body = try await engine.verifyVaultHistoryBody(fetched, transactionID: id)
        try saveHistoryBody(.init(transactionID: id.lowercased(), body: body), profileID: profileID)
        return body
    }

    func recoveryDocument(for profile: WalletProfile) throws -> ProtectedVaultRecoveryDocument {
        guard storageError == nil else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "Vault storage is unavailable.")
        }
        let backup = ProtectedVaultRecoveryBackup(
            version: 1, walletFingerprint: Self.fingerprint(for: profile), network: profile.network,
            vaults: vaults(for: profile.id), setupDrafts: setupDrafts(for: profile.id),
            timeLockedSetupDrafts: timeLockedSetupDrafts(for: profile.id),
            historyBodies: historyBodiesByProfileID[profile.id.uuidString]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(backup)
        guard data.count <= 20_000_000 else {
            throw KasSignerEngine.EngineError.javascript("The vault recovery file is too large. No history was discarded.")
        }
        return ProtectedVaultRecoveryDocument(data: data)
    }

    func restoreRecoveryDocument(_ document: ProtectedVaultRecoveryDocument,
                                 for profile: WalletProfile,
                                 engine: KasSignerEngine) async throws -> VaultRecoveryImportResult {
        guard storageError == nil else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "Vault storage is unavailable.")
        }
        guard document.data.count <= 20_000_000 else {
            throw KasSignerEngine.EngineError.javascript("The vault recovery file is too large.")
        }
        let backup = try JSONDecoder().decode(ProtectedVaultRecoveryBackup.self, from: document.data)
        guard backup.version == 1,
              backup.walletFingerprint == Self.fingerprint(for: profile),
              KaspaNetwork(rawValue: profile.network) != nil,
              backup.network == nil || backup.network == profile.network else {
            throw KasSignerEngine.EngineError.javascript("This recovery file does not belong to the selected account and network.")
        }
        guard Set(backup.vaults.map(\.id)).count == backup.vaults.count else {
            throw KasSignerEngine.EngineError.javascript("The recovery file contains duplicate vault records.")
        }
        guard Set(backup.setupDrafts.map(\.id)).count == backup.setupDrafts.count else {
            throw KasSignerEngine.EngineError.javascript("The recovery file contains duplicate setup drafts.")
        }
        guard backup.setupDrafts.allSatisfy({
            [2, 3, 4].contains($0.effectiveScriptVersion)
                && ($0.effectiveScriptVersion < 3 || $0.recoveryPath == .emergencyAnytime)
        }) else {
            throw KasSignerEngine.EngineError.javascript("The recovery file contains unsupported vault rules.")
        }
        let incomingTimeLockedDrafts = backup.timeLockedSetupDrafts ?? []
        guard Set(incomingTimeLockedDrafts.map(\.id)).count == incomingTimeLockedDrafts.count else {
            throw KasSignerEngine.EngineError.javascript("The recovery file contains duplicate time-locked vault drafts.")
        }
        try validateRecoveryAccountCollisions(vaults: backup.vaults, drafts: backup.setupDrafts,
                                              timeLocked: incomingTimeLockedDrafts, profileID: profile.id)
        for journal in backup.vaults.map({ $0.spendReceipts ?? [] }) + incomingTimeLockedDrafts.map({ $0.spendReceipts ?? [] }) {
            guard Set(journal.map(\.id)).count == journal.count else { throw VaultRecoveryMerge.conflict() }
            _ = try VaultSpendReceipt.merge([], journal)
        }
        for draft in incomingTimeLockedDrafts {
            try await validateTimeLockedRecoveryDraft(draft, for: profile, engine: engine)
            try await validateFundingAttempt(draft.fundingAttempt, address: draft.vaultAddress, fundingID: draft.fundingTransactionID,
                network: profile.network, engine: engine)
        }
        for vault in backup.vaults {
            try await validateFundingAttempt(vault.fundingAttempt, address: vault.vaultAddress, fundingID: vault.fundingTransactionID,
                network: profile.network, engine: engine)
            guard let index = vault.ownerDerivationIndex,
                  index >= 0,
                  !vault.approvedAddresses.isEmpty,
                  let recovery = vault.recoveryAddress,
                  let path = vault.recoveryPath,
                  let owner = vault.ownerPublicKey,
                  let script = vault.redeemScriptHex,
                  let address = vault.vaultAddress,
                  (0...365).contains(vault.delayDays),
                  (0...23).contains(vault.delayHours),
                  (0...59).contains(vault.delayMinutes) else {
                throw KasSignerEngine.EngineError.javascript("The recovery file contains an incomplete vault descriptor.")
            }
            let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
            guard minutes > 0 else {
                throw KasSignerEngine.EngineError.javascript("The recovery file contains an invalid security delay.")
            }
            let derived = try await engine.deriveProtectedVault(
                profile: profile, receiveIndex: index,
                approvedAddresses: vault.approvedAddresses,
                recoveryAddress: recovery,
                emergencyAnytime: path == .emergencyAnytime,
                delayDAA: UInt64(minutes) * 600,
                scriptVersion: vault.effectiveScriptVersion
            )
            guard derived.scriptVersion == vault.effectiveScriptVersion,
                  derived.ownerPublicKey.caseInsensitiveCompare(owner) == .orderedSame,
                  derived.redeemScriptHex.caseInsensitiveCompare(script) == .orderedSame,
                  derived.vaultAddress.caseInsensitiveCompare(address) == .orderedSame else {
                throw KasSignerEngine.EngineError.javascript("A vault descriptor does not match this wallet and its covenant rules.")
            }
            let pendingOutpoints = vault.pendingWithdrawals.compactMap(\.pendingOutpoint)
            guard Set(vault.pendingWithdrawals.map(\.id)).count == vault.pendingWithdrawals.count,
                  Set(pendingOutpoints).count == pendingOutpoints.count else {
                throw KasSignerEngine.EngineError.javascript("The recovery file contains duplicate pending withdrawals.")
            }
            for pending in vault.pendingWithdrawals {
                guard pending.outputIndex == nil || pending.outputIndex == 0,
                      pending.pendingBlockDAAScore.map({ CovenantDAAMaturity.pendingThreshold(blockDAA: $0, delayDAA: UInt64(minutes) * 600) != nil }) ?? true,
                      pending.amountSompi.map({ $0 > 0 }) ?? true,
                      pending.covenantID.map(ExternalVaultDiscoveryClient.validID) ?? true,
                      pending.transactionID.isEmpty || ExternalVaultDiscoveryClient.validID(pending.transactionID),
                      pending.completionTransactionID.map(ExternalVaultDiscoveryClient.validID) ?? true else {
                    throw KasSignerEngine.EngineError.javascript("The recovery file contains invalid pending-output details.")
                }
                let expected = try await engine.deriveProtectedVaultPendingWithRecovery(
                    vault: vault, destination: pending.destinationAddress
                )
                guard expected.pendingAddress.caseInsensitiveCompare(pending.pendingAddress) == .orderedSame else {
                    throw KasSignerEngine.EngineError.javascript("A pending withdrawal address does not match its covenant rules.")
                }
            }
        }
        var incomingHistory: [VaultHistoryBody] = []
        for entry in backup.historyBodies ?? [] {
            let body = try await engine.verifyVaultHistoryBody(entry.body, transactionID: entry.transactionID)
            incomingHistory.append(.init(transactionID: entry.transactionID.lowercased(), body: body))
        }
        // Descriptor verification suspends on the runtime. Recheck account ownership
        // against current state before making a single atomic storage update.
        try validateRecoveryAccountCollisions(vaults: backup.vaults, drafts: backup.setupDrafts,
                                              timeLocked: incomingTimeLockedDrafts, profileID: profile.id)
        var updatedRecords = 0
        var mergedVaults = vaults
        var mergedDrafts = setupDrafts
        var mergedTimeLocked = timeLockedSetupDrafts
        var imported: [ProtectedVault] = []
        var importedDrafts: [ProtectedVaultSetupDraft] = []
        var importedTimeLockedDrafts: [TimeLockedVaultSetupDraft] = []
        for item in backup.vaults.map({ $0.reassociated(to: profile.id) }) {
            if let index = mergedVaults.firstIndex(where: { $0.id == item.id }) {
                let merged = try VaultRecoveryMerge.protectedVault(mergedVaults[index], item)
                if merged != mergedVaults[index] { updatedRecords += 1 }
                mergedVaults[index] = merged
            } else { mergedVaults.append(item); imported.append(item) }
        }
        for item in backup.setupDrafts.map({ $0.reassociated(to: profile.id) }) {
            if let index = mergedDrafts.firstIndex(where: { $0.id == item.id }) {
                let merged = try VaultRecoveryMerge.setup(mergedDrafts[index], item)
                if merged != mergedDrafts[index] { updatedRecords += 1 }
                mergedDrafts[index] = merged
            } else { mergedDrafts.append(item); importedDrafts.append(item) }
        }
        for item in incomingTimeLockedDrafts.map({ $0.reassociated(to: profile.id) }) {
            if let index = mergedTimeLocked.firstIndex(where: {
                $0.id == item.id || (item.fundingOutpoint != nil && $0.profileID == item.profileID
                    && $0.fundingOutpoint == item.fundingOutpoint)
            }) {
                let merged = try VaultRecoveryMerge.timeLocked(mergedTimeLocked[index], item.reidentified(to: mergedTimeLocked[index].id))
                if merged != mergedTimeLocked[index] { updatedRecords += 1 }
                mergedTimeLocked[index] = merged
            } else { mergedTimeLocked.append(item); importedTimeLockedDrafts.append(item) }
        }
        let mergedHistory = try VaultHistoryBody.merge(historyBodiesByProfileID[profile.id.uuidString] ?? [], incomingHistory)
        let recordsInFile = backup.vaults.count + backup.setupDrafts.count + incomingTimeLockedDrafts.count
        guard commit({
            historyBodiesByProfileID[profile.id.uuidString] = mergedHistory
            vaults = mergedVaults
            setupDrafts = mergedDrafts
            timeLockedSetupDrafts = mergedTimeLocked
            walletFingerprintsByProfileID[profile.id.uuidString] = Self.fingerprint(for: profile)
        }) else {
            throw KasSignerEngine.EngineError.javascript("The restored vault records could not be saved.")
        }
        return VaultRecoveryImportResult(
            protectedVaults: imported.filter { $0.status != .localDraft }.count,
            timeLockedVaults: importedTimeLockedDrafts.filter { $0.fundingTransactionID != nil }.count,
            protectedSetupDrafts: importedDrafts.count + imported.filter { $0.status == .localDraft }.count,
            timeLockedSetupDrafts: importedTimeLockedDrafts.filter { $0.fundingTransactionID == nil }.count,
            recordsInFile: recordsInFile, updatedRecords: updatedRecords
        )
    }

    private func validateRecoveryAccountCollisions(vaults incomingVaults: [ProtectedVault],
                                                  drafts incomingDrafts: [ProtectedVaultSetupDraft],
                                                  timeLocked incomingTimeLocked: [TimeLockedVaultSetupDraft],
                                                  profileID: UUID) throws {
        let incomingIDs = Set(incomingVaults.map(\.id) + incomingDrafts.map(\.id)
                              + incomingTimeLocked.map(\.id))
        let foreignIDs = Set(vaults.filter { $0.profileID != profileID }.map(\.id)
                             + setupDrafts.filter { $0.profileID != profileID }.map(\.id)
                             + timeLockedSetupDrafts.filter { $0.profileID != profileID }.map(\.id))
        guard incomingIDs.isDisjoint(with: foreignIDs) else {
            throw KasSignerEngine.EngineError.javascript(
                "A recovery record ID is already used by another account. No records were imported.")
        }
    }

    private func validateTimeLockedRecoveryDraft(_ draft: TimeLockedVaultSetupDraft,
                                                 for profile: WalletProfile,
                                                 engine: KasSignerEngine) async throws {
        func invalid(_ message: String = "The recovery file contains an inconsistent Time-Locked Vault record.") -> KasSignerEngine.EngineError {
            .javascript(message)
        }
        func isTransactionID(_ value: String?) -> Bool {
            guard let value, value.count == 64 else { return false }
            return value.allSatisfy(\.isHexDigit)
        }

        guard [1, 2, 3].contains(draft.effectiveScriptVersion),
              draft.amountSompi.map({ $0 > 0 }) ?? true,
              draft.locktimeDAA.map({ $0 > 0 }) ?? true,
              draft.covenantID.map(isTransactionID) ?? true,
              draft.fundingTransactionID.map(isTransactionID) ?? true,
              draft.claimTransactionID.map(isTransactionID) ?? true else {
            throw invalid()
        }

        if draft.fundingTransactionID != nil {
            guard draft.step == .funded || draft.step == .spent,
                  draft.amountSompi.map({ $0 > 0 }) == true,
                  draft.covenantID.map(isTransactionID) == true,
                  draft.claimTransactionID == nil || draft.step == .spent,
                  draft.step != .spent || draft.claimTransactionID != nil,
                  let locktime = draft.locktimeDAA, locktime > 0,
                  let ownerIndex = draft.ownerDerivationIndex,
                  let ownerKey = draft.ownerPublicKey, !ownerKey.isEmpty,
                  let script = draft.redeemScriptHex, !script.isEmpty,
                  let vaultAddress = draft.vaultAddress, !vaultAddress.isEmpty,
                  let nonce = draft.nonceHex, !nonce.isEmpty,
                  !draft.destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw invalid("The recovery file contains an incomplete funded Time-Locked Vault descriptor.")
            }
            let derived: TimeLockedDestinationDescriptor
            do {
                derived = try await engine.deriveTimeLockedDestination(
                    profile: profile,
                    receiveIndex: Int(ownerIndex),
                    destination: draft.destination,
                    locktimeDAA: locktime,
                    nonceHex: nonce,
                    scriptVersion: draft.effectiveScriptVersion
                )
            } catch {
                throw invalid("A Time-Locked Vault descriptor could not be verified for this wallet.")
            }
            guard derived.ownerDerivationIndex == ownerIndex,
                  derived.destinationAddress.caseInsensitiveCompare(draft.destination) == .orderedSame,
                  derived.locktimeDAA == locktime,
                  derived.nonceHex.caseInsensitiveCompare(nonce) == .orderedSame,
                  derived.ownerPublicKey.caseInsensitiveCompare(ownerKey) == .orderedSame,
                  derived.redeemScriptHex.caseInsensitiveCompare(script) == .orderedSame,
                  derived.vaultAddress.caseInsensitiveCompare(vaultAddress) == .orderedSame else {
                throw invalid("A Time-Locked Vault descriptor does not match this wallet and its covenant rules.")
            }
        } else {
            guard draft.claimTransactionID == nil,
                  draft.fundingOutputIndex == nil,
                  draft.step == .rules || draft.step == .fundingDetails else {
                throw invalid("The recovery file contains an inconsistent unfunded Time-Locked Vault setup draft.")
            }
        }
    }

    func vaults(for profileID: UUID) -> [ProtectedVault] {
        vaults
            .filter { $0.profileID == profileID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func watchedAddresses(for profileID: UUID?) -> [String] {
        guard let profileID else { return [] }
        let protectedAddresses = vaults(for: profileID).flatMap { vault in
            [vault.vaultAddress].compactMap { $0 }
                + vault.pendingWithdrawals
                    .filter { $0.isActive }
                    .map(\.pendingAddress)
        }
        let timeLockedAddresses = timeLockedSetupDrafts(for: profileID)
            .filter { $0.fundingTransactionID != nil }.compactMap(\.vaultAddress)
        return Array(Set(protectedAddresses + timeLockedAddresses)).sorted()
    }

    func setupDrafts(for profileID: UUID) -> [ProtectedVaultSetupDraft] {
        setupDrafts
            .filter { $0.profileID == profileID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func setupDraft(id: UUID) -> ProtectedVaultSetupDraft? {
        setupDrafts.first { $0.id == id }
    }

    func timeLockedSetupDrafts(for profileID: UUID) -> [TimeLockedVaultSetupDraft] {
        timeLockedSetupDrafts
            .filter { $0.profileID == profileID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func timeLockedSetupDraft(id: UUID) -> TimeLockedVaultSetupDraft? {
        timeLockedSetupDrafts.first { $0.id == id }
    }

    @discardableResult
    func saveTimeLockedSetupDraft(_ draft: TimeLockedVaultSetupDraft) -> Bool {
        // Setup views may finish navigation callbacks after funding has saved.
        // Treat those stale setup saves as no-ops, preserving the on-chain record.
        if let current = timeLockedSetupDraft(id: draft.id),
           current.fundingTransactionID != nil || current.fundingAttempt != nil,
           draft.step == .rules || draft.step == .fundingDetails {
            return true
        }
        return commit {
            if let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == draft.id }) {
                timeLockedSetupDrafts[index] = draft
            } else {
                timeLockedSetupDrafts.append(draft)
            }
        }
    }

    @discardableResult
    func recordTimeLockedFunding(
        id: UUID, transactionID: String, descriptor: TimeLockedDestinationDescriptor,
        amountSompi: UInt64, covenantID: String, outputIndex: UInt32
    ) -> Bool {
        guard var draft = timeLockedSetupDraft(id: id), draft.fundingTransactionID == nil else { return false }
        draft.scriptVersion = descriptor.effectiveScriptVersion
        draft.destination = descriptor.destinationAddress
        draft.nonceHex = descriptor.nonceHex
        draft.locktimeDAA = descriptor.locktimeDAA
        draft.ownerDerivationIndex = descriptor.ownerDerivationIndex
        draft.ownerPublicKey = descriptor.ownerPublicKey
        draft.redeemScriptHex = descriptor.redeemScriptHex
        draft.vaultAddress = descriptor.vaultAddress
        draft.amountSompi = amountSompi
        draft.covenantID = covenantID
        draft.fundingTransactionID = transactionID
        draft.fundingOutputIndex = outputIndex
        draft.step = .funded
        return saveTimeLockedSetupDraft(draft)
    }

    @discardableResult
    func recordTimeLockedClaim(id: UUID, transactionID: String, fundingOutputIndex: UInt32? = nil) -> Bool {
        guard var draft = timeLockedSetupDraft(id: id), draft.fundingTransactionID != nil,
              draft.claimTransactionID == nil else { return false }
        if let fundingOutputIndex {
            guard draft.fundingOutputIndex == nil || draft.fundingOutputIndex == fundingOutputIndex else { return false }
            draft.fundingOutputIndex = fundingOutputIndex
        }
        draft.claimTransactionID = transactionID
        if let source = draft.fundingOutpoint {
            var receipts = draft.spendReceipts ?? []
            VaultSpendReceipt.observe(.init(sourceOutpoint: source, transactionID: transactionID, kind: .timeClaim,
                acceptancePending: true), in: &receipts)
            draft.spendReceipts = receipts
        }
        draft.step = .spent
        return saveTimeLockedSetupDraft(draft)
    }

    @discardableResult
    func removeTimeLockedSetupDraft(id: UUID) -> Bool {
        guard storageError == nil || retryStorage() else { return false }
        guard let draft = timeLockedSetupDraft(id: id), draft.fundingTransactionID == nil, draft.fundingAttempt == nil else { return false }
        return commit {
            timeLockedSetupDrafts.removeAll { $0.id == id }
            lastOpenedAtByItemKey = lastOpenedAtByItemKey.filter { !$0.key.hasSuffix(":\(id.uuidString)") }
        }
    }

    @discardableResult
    func setArchived(
        _ archived: Bool,
        for id: UUID,
        type: VaultArchiveRecordType,
        at date: Date = .now
    ) -> Bool {
        switch type {
        case .protected:
            guard let index = vaults.firstIndex(where: { $0.id == id }) else { return false }
            if archived {
                guard vaults[index].status != .localDraft,
                      vaults[index].archivedAt == nil else { return false }
                return commit { vaults[index].archivedAt = date }
            }
            guard vaults[index].archivedAt != nil else { return false }
            return commit { vaults[index].archivedAt = nil }

        case .timeLocked:
            guard let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == id }) else { return false }
            if archived {
                guard timeLockedSetupDrafts[index].fundingTransactionID != nil,
                      timeLockedSetupDrafts[index].archivedAt == nil else { return false }
                return commit { timeLockedSetupDrafts[index].archivedAt = date }
            }
            guard timeLockedSetupDrafts[index].fundingTransactionID != nil,
                  timeLockedSetupDrafts[index].archivedAt != nil else { return false }
            return commit { timeLockedSetupDrafts[index].archivedAt = nil }
        }
    }

    func recordOpenedTimeLockedDraft(id: UUID, profileID: UUID, at date: Date = .now) {
        recordOpened(id: id, profileID: profileID, at: date)
    }

    func lastOpenedAt(id: UUID, profileID: UUID) -> Date? {
        lastOpenedAtByItemKey[lastOpenedItemKey(id: id, profileID: profileID)]
    }

    func recordMatureReview(vaultID: UUID, pendingID: UUID, output: WalletUTXO, currentDAA: UInt64,
                            preferences: AppPreferences) {
        guard let vault = vaults.first(where: { $0.id == vaultID }),
              let pending = vault.pendingWithdrawals.first(where: { $0.id == pendingID && $0.isActive }),
              pending.matches(output), let block = pending.pendingBlockDAAScore, block > 0 else { return }
        let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
        guard minutes > 0, CovenantDAAMaturity.pendingIsSpendable(
            currentDAA: currentDAA, blockDAA: block, delayDAA: UInt64(minutes) * 600) else { return }
        var state = refreshState(for: vaultID)
        guard !state.isStale,
              var info = state.lastSuccessfulInfo, info.network == preferences.network.title,
              info.nodeLabel == ProtectedVaultNodeLabel.make(preferences: preferences) else { return }
        var reviews = info.matureReviewOutpoints ?? [:]
        let outpoint = output.id.lowercased()
        guard reviews[outpoint] != block else { return }
        reviews[outpoint] = block
        info.matureReviewOutpoints = reviews
        info.currentDAAScore = currentDAA
        state.updateCachedInfo(info)
        setRefreshState(state, for: vaultID)
    }

    func refreshState(for vaultID: UUID) -> ProtectedVaultRefreshState {
        refreshStates[vaultID] ?? refreshStatesByVaultID[vaultID.uuidString] ?? ProtectedVaultRefreshState()
    }

    private func setRefreshState(_ state: ProtectedVaultRefreshState, for vaultID: UUID) {
        refreshStates[vaultID] = state
        _ = commit { refreshStatesByVaultID[vaultID.uuidString] = state }
    }

    private func interruptRefresh(id: UUID, startedAt: Date) {
        var state = refreshState(for: id)
        if state.interrupt(ifStartedAt: startedAt) { setRefreshState(state, for: id) }
    }

    func recordOpened(id: UUID, profileID: UUID, at date: Date = .now) {
        lastOpenedAtByItemKey[lastOpenedItemKey(id: id, profileID: profileID)] = date
        guard let data = try? JSONEncoder().encode(lastOpenedAtByItemKey) else { return }
        defaults.set(data, forKey: lastOpenedStorageKey)
    }

    @discardableResult
    func saveSetupDraft(_ draft: ProtectedVaultSetupDraft) -> Bool {
        if let current = vaults.first(where: { $0.id == draft.id }), current.fundingTransactionID != nil || current.fundingAttempt != nil {
            return true // Ignore late setup callbacks after funding was journaled.
        }
        return commit {
            if let index = setupDrafts.firstIndex(where: { $0.id == draft.id }) {
                setupDrafts[index] = draft
            } else {
                setupDrafts.append(draft)
            }
        }
    }

    @discardableResult
    func removeSetupDraft(id: UUID) -> Bool {
        commit { setupDrafts.removeAll { $0.id == id } }
    }

    /// Both representations belong to one setup. Never remove a funded record.
    @discardableResult
    func cancelProtectedDraft(id: UUID) -> Bool {
        guard storageError == nil || retryStorage() else { return false }
        if let vault = vaults.first(where: { $0.id == id }) {
            guard vault.fundingAttempt == nil, vault.status == .localDraft, vault.fundingTransactionID == nil,
                  vault.fundingOutpoints.isEmpty, (vault.lockedSompi ?? 0) == 0,
                  vault.pendingWithdrawals.isEmpty, (vault.spendReceipts ?? []).isEmpty else { return false }
        }
        let removed = commit {
            setupDrafts.removeAll { $0.id == id }
            vaults.removeAll { $0.id == id }
            refreshStatesByVaultID.removeValue(forKey: id.uuidString)
            lastOpenedAtByItemKey = lastOpenedAtByItemKey.filter { !$0.key.hasSuffix(":\(id.uuidString)") }
        }
        if removed { refreshStates.removeValue(forKey: id) }
        return removed
    }

    @discardableResult
    func add(_ vault: ProtectedVault) -> Bool {
        guard !vaults.contains(where: { $0.id == vault.id }) else { return true }
        return commit { vaults.append(vault) }
    }

    @discardableResult
    func remove(id: UUID) -> Bool { cancelProtectedDraft(id: id) }

    func rename(id: UUID, to name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              let index = vaults.firstIndex(where: { $0.id == id }) else { return }
        _ = commit { vaults[index].name = trimmedName }
    }

    func renameTimeLockedVault(id: UUID, to name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty,
              let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == id }),
              timeLockedSetupDrafts[index].fundingTransactionID != nil else { return }
        _ = commit { timeLockedSetupDrafts[index].name = trimmedName }
    }

    @discardableResult
    func updateLocalFundingDraft(_ draft: ProtectedVault) -> Bool {
        guard let current = vaults.first(where: { $0.id == draft.id }),
              current.fundingAttempt == nil, current.status == .localDraft, current.fundingTransactionID == nil,
              draft.status == .localDraft, draft.fundingTransactionID == nil,
              current.profileID == draft.profileID, current.redeemScriptHex == draft.redeemScriptHex,
              current.vaultAddress == draft.vaultAddress, current.ownerPublicKey == draft.ownerPublicKey,
              current.approvedAddresses == draft.approvedAddresses, current.recoveryAddress == draft.recoveryAddress,
              current.recoveryPath == draft.recoveryPath, current.delayDays == draft.delayDays,
              current.delayHours == draft.delayHours, current.delayMinutes == draft.delayMinutes,
              current.effectiveScriptVersion == draft.effectiveScriptVersion else { return false }
        return update(id: draft.id) { existing in
            var updated = existing
            updated.amount = draft.amount
            updated.usesSendMaxFunding = draft.usesSendMaxFunding
            updated.fundingPreferences = draft.fundingPreferences
            return updated
        }
    }

    @discardableResult
    func recordFundingBroadcast(id: UUID, transactionID: String) -> Bool {
        update(id: id) { vault in
            replacing(vault, status: .fundingBroadcast,
                fundingTransactionID: transactionID, fundedAt: vault.fundedAt ?? .now,
                lockedSompi: vault.lockedSompi, fundingOutpoints: vault.fundingOutpoints,
                covenantIDs: vault.covenantIDs)
        }
    }

    @discardableResult
    func recordApprovedSpend(id: UUID, transactionID: String, remainingFundingUTXOs: [WalletUTXO]? = nil,
                             sourceOutpoint: String? = nil, recovery: Bool = false) -> Bool {
        update(id: id) { vault in
            let roots = remainingFundingUTXOs?.map(\.id) ?? []
            var receipts = vault.spendReceipts ?? []
            let consumed = vault.fundingOutpoints.filter { !roots.contains($0) }
            if let source = sourceOutpoint ?? (consumed.count == 1 ? consumed[0] : nil) {
                VaultSpendReceipt.observe(.init(sourceOutpoint: source, transactionID: transactionID,
                    kind: recovery ? .recovery : .approved), in: &receipts)
            }
            let active = vault.pendingWithdrawals.contains { $0.isActive && $0.pendingOutpoint != nil }
            let status: ProtectedVault.Status = active ? .pendingWithdrawal : (roots.isEmpty ? .spent : .active)
            let balance = remainingFundingUTXOs.flatMap { Self.knownBalance(roots: $0, pending: vault.pendingWithdrawals) }
            return replacing(vault, status: status,
                fundingTransactionID: vault.fundingTransactionID, fundedAt: vault.fundedAt,
                approvedWithdrawalTransactionID: status == .spent ? transactionID : nil,
                lockedSompi: status == .spent ? 0 : (balance ?? vault.lockedSompi),
                fundingOutpoints: roots, covenantIDs: status == .spent ? [] : vault.covenantIDs, spendReceipts: receipts.isEmpty ? nil : receipts)
        }
    }

    @discardableResult
    func recordPendingWithdrawal(id: UUID, destination: String,
                                 pendingAddress: String, transactionID: String,
                                 pendingBalanceSompi: UInt64? = nil,
                                 pendingBlockDAAScore: UInt64? = nil,
                                 covenantID: String? = nil,
                                 remainingFundingUTXOs: [WalletUTXO]? = nil, sourceOutpoint: String? = nil) -> Bool {
        let outpoint = transactionID.isEmpty ? nil : "\(transactionID.lowercased()):0"
        if let outpoint, vaults.first(where: { $0.id == id })?.pendingWithdrawals.contains(where: {
            $0.pendingOutpoint == outpoint && $0.completedAt != nil
        }) == true { return false }
        return update(id: id) { vault in
            let prior = vault.pendingWithdrawals.first {
                $0.isActive && ((outpoint != nil && $0.pendingOutpoint == outpoint)
                    || ($0.pendingOutpoint == nil && $0.pendingAddress.caseInsensitiveCompare(pendingAddress) == .orderedSame))
            }
            let pending = ProtectedVault.PendingWithdrawal(
                id: prior?.id ?? UUID(), destinationAddress: destination, pendingAddress: pendingAddress,
                transactionID: transactionID, createdAt: prior?.createdAt ?? .now,
                outputIndex: transactionID.isEmpty ? nil : 0, covenantID: covenantID ?? prior?.covenantID,
                amountSompi: pendingBalanceSompi ?? prior?.amountSompi,
                pendingBlockDAAScore: pendingBlockDAAScore ?? prior?.pendingBlockDAAScore,
                completionReviewRequested: prior?.completionReviewRequested)
            let existing = vault.pendingWithdrawals.filter { $0.id != prior?.id }
            let roots = remainingFundingUTXOs?.map(\.id) ?? vault.fundingOutpoints
            let balance = remainingFundingUTXOs.flatMap { Self.knownBalance(roots: $0, pending: existing + [pending]) }
            var receipts = vault.spendReceipts ?? []
            let consumed = vault.fundingOutpoints.filter { !roots.contains($0) }
            if let source = sourceOutpoint ?? (consumed.count == 1 ? consumed[0] : nil), !transactionID.isEmpty {
                VaultSpendReceipt.observe(.init(sourceOutpoint: source, transactionID: transactionID, kind: .delayStart), in: &receipts)
            }
            return replacing(vault, status: .pendingWithdrawal,
                fundingTransactionID: vault.fundingTransactionID, fundedAt: vault.fundedAt,
                lockedSompi: balance ?? vault.lockedSompi ?? pendingBalanceSompi,
                fundingOutpoints: roots, covenantIDs: vault.covenantIDs,
                pendingWithdrawals: existing + [pending], spendReceipts: receipts.isEmpty ? nil : receipts)
        }
    }

    func rememberPendingDestination(id: UUID, destination: String, pendingAddress: String) {
        update(id: id) { vault in
            guard !vault.pendingWithdrawals.contains(where: {
                $0.pendingAddress == pendingAddress && $0.isActive
            }) else { return vault }
            let pending = ProtectedVault.PendingWithdrawal(
                destinationAddress: destination, pendingAddress: pendingAddress,
                transactionID: ""
            )
            return replacing(vault, status: vault.status,
                fundingTransactionID: vault.fundingTransactionID, fundedAt: vault.fundedAt,
                lockedSompi: vault.lockedSompi, fundingOutpoints: vault.fundingOutpoints,
                covenantIDs: vault.covenantIDs,
                pendingWithdrawals: vault.pendingWithdrawals + [pending])
        }
    }

    @discardableResult
    func completePendingWithdrawal(
        id: UUID,
        pendingID: UUID,
        transactionID: String,
        outcome: ProtectedVault.PendingWithdrawal.CompletionOutcome
    ) -> Bool {
        guard vaults.first(where: { $0.id == id })?.pendingWithdrawals.contains(where: {
            $0.id == pendingID && $0.isActive
        }) == true else { return false }
        return update(id: id) { vault in
            let pending = vault.pendingWithdrawals.map { item in
                item.id == pendingID
                    ? ProtectedVault.PendingWithdrawal(id: item.id,
                        destinationAddress: item.destinationAddress,
                        pendingAddress: item.pendingAddress,
                        transactionID: item.transactionID,
                        createdAt: item.createdAt,
                        completionTransactionID: transactionID,
                        completionOutcome: outcome,
                        outputIndex: item.outputIndex, covenantID: item.covenantID, amountSompi: item.amountSompi,
                        pendingBlockDAAScore: item.pendingBlockDAAScore,
                        completionReviewRequested: nil,
                        completedAt: .now)
                    : item
            }
            let active = pending.contains { $0.isActive && $0.pendingOutpoint != nil }
            let status: ProtectedVault.Status = active ? .pendingWithdrawal : (vault.fundingOutpoints.isEmpty ? .spent : .active)
            let amount = vault.pendingWithdrawals.first { $0.id == pendingID }?.amountSompi
            let balance: UInt64?
            if status == .spent { balance = 0 }
            else if let total = vault.lockedSompi, let amount, total >= amount { balance = total - amount }
            else { balance = vault.lockedSompi }
            var receipts = vault.spendReceipts ?? []
            if let source = vault.pendingWithdrawals.first(where: { $0.id == pendingID })?.pendingOutpoint {
                VaultSpendReceipt.observe(.init(sourceOutpoint: source, transactionID: transactionID,
                    kind: outcome == .recovery ? .pendingRecovery : .delayCompleted), in: &receipts)
            }
            return replacing(vault, status: status,
                fundingTransactionID: vault.fundingTransactionID, fundedAt: vault.fundedAt,
                lockedSompi: balance,
                fundingOutpoints: vault.fundingOutpoints, covenantIDs: vault.covenantIDs,
                pendingWithdrawals: pending, spendReceipts: receipts.isEmpty ? nil : receipts)
        }
    }

    func setCompletionReviewRequested(id: UUID, pendingID: UUID, requested: Bool) {
        update(id: id) { vault in
            let pending = vault.pendingWithdrawals.map { item in
                guard item.id == pendingID, item.isActive else { return item }
                return ProtectedVault.PendingWithdrawal(
                    id: item.id,
                    destinationAddress: item.destinationAddress,
                    pendingAddress: item.pendingAddress,
                    transactionID: item.transactionID,
                    createdAt: item.createdAt,
                    completionTransactionID: item.completionTransactionID,
                    completionOutcome: item.completionOutcome,
                    outputIndex: item.outputIndex, covenantID: item.covenantID, amountSompi: item.amountSompi,
                    pendingBlockDAAScore: item.pendingBlockDAAScore,
                    completionReviewRequested: requested ? true : nil,
                    completedAt: item.completedAt
                )
            }
            return replacing(
                vault,
                status: vault.status,
                fundingTransactionID: vault.fundingTransactionID,
                fundedAt: vault.fundedAt,
                lockedSompi: vault.lockedSompi,
                fundingOutpoints: vault.fundingOutpoints,
                covenantIDs: vault.covenantIDs,
                pendingWithdrawals: pending
            )
        }
    }

    @discardableResult
    func updateOnChainFunding(id: UUID, utxos: [WalletUTXO]) -> Bool {
        var total: UInt64 = 0
        for utxo in utxos {
            let addition = total.addingReportingOverflow(utxo.amount)
            guard !addition.overflow else { return false }
            total = addition.partialValue
        }
        return update(id: id) { vault in
            let covenantIDs = utxos.compactMap(\.covenantID).sorted()
            let onChainStatus: ProtectedVault.Status
            let onChainBalance: UInt64
            let onChainOutpoints: [String]
            let onChainCovenantIDs: [String]
            // An approved withdrawal is terminal for this vault record. A
            // concurrent address refresh can return a stale funding UTXO,
            // and a later empty refresh must not regress the status to
            // Funding Broadcast after that withdrawal has been recorded.
            if vault.status == .spent || vault.approvedWithdrawalTransactionID != nil {
                onChainStatus = .spent
                onChainBalance = 0
                onChainOutpoints = []
                onChainCovenantIDs = []
            } else if utxos.isEmpty {
                onChainStatus = vault.status == .pendingWithdrawal
                    ? .pendingWithdrawal
                    : (vault.fundingTransactionID == nil ? .localDraft : .fundingBroadcast)
                onChainOutpoints = []
                onChainCovenantIDs = []
                // While a delayed withdrawal is in progress, the original vault
                // address is expected to be empty. Preserve its last known value.
                onChainBalance = vault.status == .pendingWithdrawal ? (vault.lockedSompi ?? 0) : 0
            } else if utxos.allSatisfy({
                ProtectedVaultStageOutput(utxo: $0).isCovenantTagged
            }) {
                onChainStatus = .active
                onChainBalance = total
                onChainOutpoints = utxos.map(\.id).sorted()
                onChainCovenantIDs = covenantIDs
            } else {
                onChainStatus = .incompatibleFunding
                onChainBalance = total
                onChainOutpoints = utxos.map(\.id).sorted()
                onChainCovenantIDs = covenantIDs
            }
            return replacing(vault,
                status: onChainStatus,
                fundingTransactionID: vault.fundingTransactionID, fundedAt: vault.fundedAt,
                lockedSompi: onChainBalance, fundingOutpoints: onChainOutpoints,
                covenantIDs: onChainCovenantIDs)
        }
    }

    @discardableResult
    func refreshOnChain(
        id: UUID,
        engine: KasSignerEngine,
        preferences: AppPreferences,
        isCurrent: @escaping () -> Bool = { true }
    ) async throws -> [WalletUTXO] {
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        return try await refreshCoordinator.run(key: .vault(id), context: context) {
            guard isCurrent(), context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { throw CancellationError() }
            return try await self.performProtectedVaultRefresh(id: id, engine: engine, preferences: preferences, isCurrent: isCurrent)
        }
    }

    private func performProtectedVaultRefresh(id: UUID, engine: KasSignerEngine,
                                              preferences: AppPreferences, isCurrent: () -> Bool = { true }) async throws -> [WalletUTXO] {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard storageError == nil || retryStorage() else {
            throw KasSignerEngine.EngineError.javascript(storageError ?? "Vault storage is unavailable.")
        }
        guard var vault = vaults.first(where: { $0.id == id }),
              let address = vault.vaultAddress else { return [] }
        guard address.hasPrefix(preferences.network.addressPrefix) else { throw ExternalVaultDiscoveryError.changedDuringRefresh }

        let now = Date()
        let network = preferences.network.title
        let nodeLabel = ProtectedVaultNodeLabel.make(preferences: preferences)
        var state = refreshState(for: id)
        state.begin(at: now, network: network, nodeLabel: nodeLabel)
        setRefreshState(state, for: id)

        let selectedNetwork = preferences.network
        let nodeConfiguration = preferences.nodeConfiguration
        do {
            let result = try await engine.syncAddress(address, nodeConfiguration: nodeConfiguration)
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
            var pendingUTXOs: [WalletUTXO] = []
            var discovered: [VerifiedExternalPendingWithdrawal] = []
            var completions: [VerifiedExternalPendingCompletion] = []
            var rootCompletions: [VerifiedExternalRootCompletion] = []
            var completedLifecycles: [VerifiedExternalPendingLifecycle] = []
            var revertedStarts: [ExternalPendingWithdrawalCandidate] = []
            var recordedRoots: [VerifiedExternalRootCompletion] = []
            do {
                for pendingAddress in Set(vault.pendingWithdrawals.filter { $0.pendingOutpoint != nil }.map(\.pendingAddress)) {
                    let pendingResult = try await engine.syncAddress(pendingAddress, nodeConfiguration: nodeConfiguration)
                    try Task.checkCancellation()
                    guard isCurrent() else { throw CancellationError() }
                    pendingUTXOs.append(contentsOf: pendingResult.utxos)
                }
                // Save positive live evidence before consulting historical services.
                // Unresolved sources stay tracked, and only a complete proof marks
                // refresh successful. An indexer outage cannot hide reopened funds.
                if !result.utxos.isEmpty || !pendingUTXOs.isEmpty {
                    try Task.checkCancellation()
                    guard isCurrent(), preferences.network == selectedNetwork,
                          NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                        throw ExternalVaultDiscoveryError.changedDuringRefresh
                    }
                    guard try applyVerifiedRefresh(snapshot: vault, roots: result.utxos, pendingUTXOs: pendingUTXOs,
                        discovered: [], completeHistory: false,
                        info: .init(checkedAt: .now, network: network, nodeLabel: nodeLabel)),
                          let updated = vaults.first(where: { $0.id == id }) else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
                    vault = updated
                }
                // A spent address can receive another deposit, which may already
                // have moved to a pending output on another device. Saved status
                // must not prevent discovery of that new on-chain lifecycle.
                do {
                    var historical: [ExternalPendingWithdrawalCandidate] = []
                    discovered = try await ExternalVaultDiscoveryClient(network: selectedNetwork, cachedBody: { transactionID in
                        try await self.cachedHistoryBody(id: transactionID, profileID: vault.profileID, engine: engine)
                    }, fetchBody: { transactionID, blocks in
                        try await self.fetchAndSaveHistoryBody(id: transactionID, blocks: blocks, profileID: vault.profileID, engine: engine, node: nodeConfiguration)
                    }).discover(vault: vault, inspectMissing: { root, parent, spend, transactionID, blocks in
                        if let candidate = try await engine.inspectExternalPending(root: root, parent: parent, spend: spend,
                            transactionID: transactionID, nodeConfiguration: nodeConfiguration) {
                            if try await engine.externalTransactionIsAccepted(id: transactionID, blocks: blocks, nodeConfiguration: nodeConfiguration) {
                                if let previous = historical.first(where: { $0.outpoint == candidate.outpoint }) {
                                    guard previous == candidate else { throw ExternalVaultDiscoveryError.incompleteHistory }
                                } else { historical.append(candidate) }
                            } else { revertedStarts.append(candidate) }
                        }
                    }) { root, parent, spend, transactionID in
                        try await engine.verifyExternalPending(root: root, parent: parent, spend: spend,
                            transactionID: transactionID, nodeConfiguration: nodeConfiguration)
                    }
                    var missing = vault.pendingWithdrawals.filter { pending in
                        pending.pendingOutpoint != nil && pending.startInvalidatedAt == nil
                            && !revertedStarts.contains(where: { $0.outpoint == pending.pendingOutpoint })
                            && !(vault.spendReceipts ?? []).contains(where: { receipt in
                                receipt.kind == .delayStart && receipt.transactionID.caseInsensitiveCompare(pending.transactionID) == .orderedSame
                                    && result.utxos.contains(where: { $0.id.caseInsensitiveCompare(receipt.sourceOutpoint) == .orderedSame })
                            })
                            && !pendingUTXOs.contains(where: { pending.matches($0) })
                            && !discovered.contains(where: { $0.outpoint == pending.pendingOutpoint })
                    }
                    for candidate in historical where !missing.contains(where: { $0.pendingOutpoint == candidate.outpoint }) {
                        missing.append(candidate.pendingRecord)
                    }
                    if !missing.isEmpty {
                        guard let root = vault.redeemScriptHex else { throw ExternalVaultDiscoveryError.incompleteHistory }
                        completions = try await ExternalVaultDiscoveryClient(network: selectedNetwork, cachedBody: { transactionID in
                        try await self.cachedHistoryBody(id: transactionID, profileID: vault.profileID, engine: engine)
                    }, fetchBody: { transactionID, blocks in
                        try await self.fetchAndSaveHistoryBody(id: transactionID, blocks: blocks, profileID: vault.profileID, engine: engine, node: nodeConfiguration)
                    }).discoverCompletions(vault: vault, missing: missing) { pending, parent, spend, transactionID, blockHash in
                            try await engine.verifyExternalPendingCompletion(root: root, pending: pending, parent: parent,
                                spend: spend, transactionID: transactionID, blockHash: blockHash, nodeConfiguration: nodeConfiguration)
                        }
                        for candidate in historical {
                            let matches = completions.filter { $0.sourceOutpoint == candidate.outpoint }
                            guard matches.count == 1 else { throw ExternalVaultDiscoveryError.incompleteHistory }
                            completedLifecycles.append(.init(candidate: candidate, completion: matches[0]))
                        }
                        let historicalOutpoints = Set(historical.map(\.outpoint))
                        completions.removeAll { historicalOutpoints.contains($0.sourceOutpoint) }
                    }
                    if let root = vault.redeemScriptHex {
                        recordedRoots = try await ExternalVaultDiscoveryClient(network: selectedNetwork, cachedBody: { transactionID in
                        try await self.cachedHistoryBody(id: transactionID, profileID: vault.profileID, engine: engine)
                    }, fetchBody: { transactionID, blocks in
                        try await self.fetchAndSaveHistoryBody(id: transactionID, blocks: blocks, profileID: vault.profileID, engine: engine, node: nodeConfiguration)
                    }).inspectRecordedRoots(vault: vault) { parent, spend, id, source in
                            try await engine.inspectExternalRootCompletion(root: root, parent: parent, spend: spend, transactionID: id, source: source)
                        }
                    }
                    let receiptSources = recordedRoots.map { $0.sourceOutpoint.lowercased() }
                    let vanishedRoots = Set(vault.fundingOutpoints.map { $0.lowercased() })
                        .union(receiptSources)
                        .union(revertedStarts.filter { candidate in vault.pendingWithdrawals.contains { $0.pendingOutpoint == candidate.outpoint } }.map { $0.sourceOutpoint.lowercased() })
                        .subtracting(result.utxos.map { $0.id.lowercased() })
                        .subtracting(discovered.map { $0.sourceOutpoint.lowercased() })
                        .subtracting(completedLifecycles.map { $0.candidate.sourceOutpoint.lowercased() })
                    if !vanishedRoots.isEmpty {
                        guard let root = vault.redeemScriptHex else { throw ExternalVaultDiscoveryError.incompleteHistory }
                        rootCompletions = try await ExternalVaultDiscoveryClient(network: selectedNetwork, cachedBody: { transactionID in
                        try await self.cachedHistoryBody(id: transactionID, profileID: vault.profileID, engine: engine)
                    }, fetchBody: { transactionID, blocks in
                        try await self.fetchAndSaveHistoryBody(id: transactionID, blocks: blocks, profileID: vault.profileID, engine: engine, node: nodeConfiguration)
                    }).discoverRootCompletions(vault: vault, missing: vanishedRoots) { parent, spend, transactionID, source, blockHash in
                            try await engine.verifyExternalRootCompletion(root: root, address: address, parent: parent, spend: spend,
                                transactionID: transactionID, source: source, blockHash: blockHash, nodeConfiguration: nodeConfiguration)
                        }
                    }
                }
            }
            guard isCurrent(), preferences.network == selectedNetwork,
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
            try Task.checkCancellation()
            var info = ProtectedVaultRefreshInfo(checkedAt: Date(), network: network, nodeLabel: nodeLabel)
            if vault.pendingWithdrawals.contains(where: \.isActive),
               vault.pendingWithdrawals.filter(\.isActive).allSatisfy({ item in
                   pendingUTXOs.contains { item.matches($0) && $0.blockDAAScore > 0 }
               }) {
                info.currentDAAScore = try? await engine.getTestnet10DAAScore(nodeConfiguration: nodeConfiguration)
                try Task.checkCancellation()
                guard isCurrent(), preferences.network == selectedNetwork,
                      NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                    throw ExternalVaultDiscoveryError.changedDuringRefresh
                }
            }
            guard try applyVerifiedRefresh(snapshot: vault, roots: result.utxos, pendingUTXOs: pendingUTXOs,
                                           discovered: discovered, completions: completions, rootCompletions: rootCompletions,
                                           completedLifecycles: completedLifecycles, revertedStarts: revertedStarts,
                                           recordedRoots: recordedRoots, info: info) else {
                throw KasSignerEngine.EngineError.javascript("The refreshed vault data could not be saved.")
            }
            return result.utxos
        } catch {
            guard !Task.isCancelled, isCurrent(), preferences.network == selectedNetwork,
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                interruptRefresh(id: id, startedAt: now)
                throw error
            }
            var failedState = refreshState(for: id)
            failedState.fail(message: VaultRefreshFailure.message(error, storageError: self.storageError))
            setRefreshState(failedState, for: id)
            throw error
        }
    }

    private static func knownBalance(roots: [WalletUTXO], pending: [ProtectedVault.PendingWithdrawal]) -> UInt64? {
        let active = pending.filter { $0.isActive && $0.pendingOutpoint != nil }
        guard active.allSatisfy({ $0.amountSompi != nil }) else { return nil }
        var total: UInt64 = 0
        for amount in roots.map(\.amount) + active.compactMap(\.amountSompi) {
            let next = total.addingReportingOverflow(amount)
            guard !next.overflow else { return nil }
            total = next.partialValue
        }
        return total
    }

    /// Called only after the configured node confirms every pending outpoint.
    /// The snapshot guard prevents async discovery from overwriting newer spends.
    @discardableResult
    func applyVerifiedRefresh(snapshot: ProtectedVault, roots: [WalletUTXO], pendingUTXOs: [WalletUTXO],
                              discovered: [VerifiedExternalPendingWithdrawal], completions: [VerifiedExternalPendingCompletion] = [],
                              rootCompletions: [VerifiedExternalRootCompletion] = [],
                              completedLifecycles: [VerifiedExternalPendingLifecycle] = [],
                              revertedStarts: [ExternalPendingWithdrawalCandidate] = [],
                              recordedRoots: [VerifiedExternalRootCompletion] = [],
                              completeHistory: Bool = true,
                              info: ProtectedVaultRefreshInfo) throws -> Bool {
        guard let index = vaults.firstIndex(where: { $0.id == snapshot.id }), vaults[index] == snapshot else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        guard Set(discovered.map(\.outpoint)).count == discovered.count else { throw ExternalVaultDiscoveryError.incompleteHistory }
        var pending = snapshot.pendingWithdrawals
        var receipts = snapshot.spendReceipts ?? []
        let rootSources = Set(roots.map { $0.id.lowercased() })
        // Migrate legacy closed pending receipts before modifying their live state.
        for item in pending {
            if let tx = item.completionTransactionID, let source = item.pendingOutpoint,
               !receipts.contains(where: { $0.sourceOutpoint.caseInsensitiveCompare(source) == .orderedSame && $0.transactionID.caseInsensitiveCompare(tx) == .orderedSame }) {
                receipts.append(.init(sourceOutpoint: source, transactionID: tx,
                    kind: item.completionOutcome == .recovery ? .pendingRecovery : .delayCompleted))
            }
        }
        for proof in recordedRoots {
            let receipt = VaultSpendReceipt(sourceOutpoint: proof.sourceOutpoint, transactionID: proof.transactionID,
                kind: proof.outcome == .recovery ? .recovery : .approved)
            if !receipts.contains(where: { $0.id == receipt.id }) { receipts.append(receipt) }
        }
        for root in roots { VaultSpendReceipt.invalidate(source: root.id, in: &receipts, at: info.checkedAt) }
        guard discovered.allSatisfy({ !rootSources.contains($0.sourceOutpoint.lowercased()) }) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        for i in pending.indices {
            let item = pending[i]
            if receipts.contains(where: { $0.kind == .delayStart && $0.transactionID.caseInsensitiveCompare(item.transactionID) == .orderedSame
                && rootSources.contains($0.sourceOutpoint.lowercased()) }) {
                guard !pendingUTXOs.contains(where: { item.matches($0) }),
                      !discovered.contains(where: { $0.outpoint == item.pendingOutpoint }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
                pending[i].startInvalidatedAt = info.checkedAt
                if let source = item.pendingOutpoint { VaultSpendReceipt.invalidate(source: source, in: &receipts, at: info.checkedAt) }
            }
        }
        for candidate in revertedStarts {
            guard !discovered.contains(where: { $0.outpoint == candidate.outpoint }),
                  !pendingUTXOs.contains(where: { candidate.pendingRecord.matches($0) }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            var receipt = VaultSpendReceipt(sourceOutpoint: candidate.sourceOutpoint, transactionID: candidate.transactionID, kind: .delayStart)
            receipt.invalidatedAt = info.checkedAt
            if let i = receipts.firstIndex(where: { $0.id == receipt.id }) { receipts[i] = receipt } else { receipts.append(receipt) }
            VaultSpendReceipt.invalidate(source: candidate.outpoint, in: &receipts, at: info.checkedAt)
            if let i = pending.firstIndex(where: { $0.pendingOutpoint == candidate.outpoint }) {
                var item = pending[i]
                item.startInvalidatedAt = info.checkedAt
                pending[i] = item
            }
        }
        // Exact live pending outputs override cached completion observations.
        for i in pending.indices {
            let item = pending[i]
            let live = pendingUTXOs.filter { item.matches($0) }
            guard live.count <= 1 else { throw ExternalVaultDiscoveryError.incompleteHistory }
            if let output = live.first {
                guard output.blockDAAScore > 0 else { throw ExternalVaultDiscoveryError.incompleteHistory }
                if let source = item.pendingOutpoint { VaultSpendReceipt.invalidate(source: source, in: &receipts, at: info.checkedAt) }
                if var start = receipts.first(where: { $0.kind == .delayStart && $0.transactionID.caseInsensitiveCompare(item.transactionID) == .orderedSame }) {
                    start.invalidatedAt = nil
                    VaultSpendReceipt.observe(start, in: &receipts)
                }
                pending[i] = .init(id: item.id, destinationAddress: item.destinationAddress, pendingAddress: item.pendingAddress,
                    transactionID: item.transactionID, createdAt: item.createdAt, outputIndex: item.outputIndex ?? 0,
                    covenantID: output.covenantID, amountSompi: output.amount, pendingBlockDAAScore: output.blockDAAScore)
            }
        }
        let lifecycleSources = Set(completedLifecycles.map { $0.candidate.sourceOutpoint.lowercased() })
        let lifecycleOutpoints = Set(completedLifecycles.map { $0.candidate.outpoint })
        guard lifecycleSources.count == completedLifecycles.count, lifecycleOutpoints.count == completedLifecycles.count,
              lifecycleSources.isDisjoint(with: discovered.map { $0.sourceOutpoint.lowercased() }),
              lifecycleSources.isDisjoint(with: rootCompletions.map { $0.sourceOutpoint.lowercased() }),
              lifecycleSources.isDisjoint(with: roots.map { $0.id.lowercased() }),
              lifecycleOutpoints.isDisjoint(with: completions.map(\.sourceOutpoint)) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        for lifecycle in completedLifecycles {
            let candidate = lifecycle.candidate, completion = lifecycle.completion
            guard ExternalVaultDiscoveryClient.validID(candidate.transactionID),
                  ExternalVaultDiscoveryClient.validID(candidate.covenantID), candidate.amount > 0,
                  ExternalVaultDiscoveryClient.validID(completion.transactionID), completion.sourceOutpoint == candidate.outpoint,
                  !pendingUTXOs.contains(where: { candidate.pendingRecord.matches($0) }),
                  !discovered.contains(where: { $0.outpoint == candidate.outpoint }) else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            let prior = pending.first { $0.pendingOutpoint == candidate.outpoint }
                ?? pending.first { $0.pendingOutpoint == nil && $0.pendingAddress == candidate.pendingAddress }
            if let prior {
                guard prior.destinationAddress == candidate.destinationAddress, prior.pendingAddress == candidate.pendingAddress,
                      prior.covenantID.map({ $0.lowercased() == candidate.covenantID.lowercased() }) ?? true,
                      prior.amountSompi.map({ $0 == candidate.amount }) ?? true,
                      true else {
                    throw ExternalVaultDiscoveryError.incompleteHistory
                }
            }
            let closed = ProtectedVault.PendingWithdrawal(id: prior?.id ?? UUID(),
                destinationAddress: candidate.destinationAddress, pendingAddress: candidate.pendingAddress,
                transactionID: candidate.transactionID, createdAt: prior?.createdAt ?? info.checkedAt,
                completionTransactionID: completion.transactionID, completionOutcome: completion.outcome,
                outputIndex: 0, covenantID: candidate.covenantID, amountSompi: candidate.amount,
                pendingBlockDAAScore: prior?.pendingBlockDAAScore,
                completionReviewRequested: prior?.completionReviewRequested,
                completedAt: prior?.completionTransactionID == completion.transactionID ? prior?.completedAt ?? info.checkedAt : info.checkedAt)
            if let prior { pending.removeAll { $0.id == prior.id } }
            pending.append(closed)
        }
        guard Set(completions.map(\.sourceOutpoint)).count == completions.count else { throw ExternalVaultDiscoveryError.incompleteHistory }
        for completion in completions {
            guard ExternalVaultDiscoveryClient.validID(completion.transactionID),
                  let i = pending.firstIndex(where: { $0.pendingOutpoint == completion.sourceOutpoint }),
                  !pendingUTXOs.contains(where: { pending[i].matches($0) }),
                  !discovered.contains(where: { $0.outpoint == completion.sourceOutpoint }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let item = pending[i]
            pending[i] = .init(id: item.id, destinationAddress: item.destinationAddress, pendingAddress: item.pendingAddress,
                transactionID: item.transactionID, createdAt: item.createdAt,
                completionTransactionID: completion.transactionID, completionOutcome: completion.outcome,
                outputIndex: item.outputIndex, covenantID: item.covenantID, amountSompi: item.amountSompi,
                pendingBlockDAAScore: item.pendingBlockDAAScore, completionReviewRequested: item.completionReviewRequested,
                completedAt: info.checkedAt)
        }
        for candidate in discovered {
            let prior = pending.first { $0.pendingOutpoint == candidate.outpoint }
                ?? pending.first { $0.pendingOutpoint == nil && $0.pendingAddress.caseInsensitiveCompare(candidate.pendingAddress) == .orderedSame }
            let item = ProtectedVault.PendingWithdrawal(id: prior?.id ?? UUID(), destinationAddress: candidate.destinationAddress,
                pendingAddress: candidate.pendingAddress, transactionID: candidate.transactionID,
                createdAt: prior?.createdAt ?? .now, outputIndex: 0, covenantID: candidate.covenantID, amountSompi: candidate.amount,
                pendingBlockDAAScore: candidate.pendingBlockDAAScore, completionReviewRequested: prior?.completionReviewRequested)
            if let prior { pending.removeAll { $0.id == prior.id } }
            pending.append(item)
        }
        for i in pending.indices where pending[i].isActive {
            let item = pending[i]
            guard item.pendingOutpoint != nil else { continue } // Unbroadcast destination hint.
            if discovered.contains(where: { $0.outpoint == item.pendingOutpoint }) { continue }
            let matches = pendingUTXOs.filter { item.matches($0) }
            if !completeHistory && matches.isEmpty { continue }
            guard matches.count == 1, matches[0].blockDAAScore > 0 else { throw ExternalVaultDiscoveryError.missingPendingOutput }
            let utxo = matches[0]
            pending[i] = .init(id: item.id, destinationAddress: item.destinationAddress, pendingAddress: item.pendingAddress,
                transactionID: item.transactionID, createdAt: item.createdAt, outputIndex: item.outputIndex ?? 0,
                covenantID: utxo.covenantID, amountSompi: utxo.amount, pendingBlockDAAScore: utxo.blockDAAScore,
                completionReviewRequested: item.completionReviewRequested)
        }
        for proof in discovered {
            VaultSpendReceipt.observe(.init(sourceOutpoint: proof.sourceOutpoint, transactionID: proof.transactionID, kind: .delayStart), in: &receipts)
        }
        for lifecycle in completedLifecycles {
            VaultSpendReceipt.observe(.init(sourceOutpoint: lifecycle.candidate.sourceOutpoint, transactionID: lifecycle.candidate.transactionID, kind: .delayStart), in: &receipts)
        }
        for proof in completions + completedLifecycles.map(\.completion) {
            VaultSpendReceipt.observe(.init(sourceOutpoint: proof.sourceOutpoint, transactionID: proof.transactionID,
                kind: proof.outcome == .recovery ? .pendingRecovery : .delayCompleted), in: &receipts)
        }
        for proof in rootCompletions {
            VaultSpendReceipt.observe(.init(sourceOutpoint: proof.sourceOutpoint, transactionID: proof.transactionID,
                kind: proof.outcome == .recovery ? .recovery : .approved), in: &receipts)
        }
        let active = pending.filter { $0.isActive && $0.pendingOutpoint != nil }
        guard Set(active.compactMap(\.pendingOutpoint)).count == active.count else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let vanished = Set(snapshot.fundingOutpoints.map { $0.lowercased() })
            .union(recordedRoots.map { $0.sourceOutpoint.lowercased() })
            .union(revertedStarts.filter { candidate in snapshot.pendingWithdrawals.contains { $0.pendingOutpoint == candidate.outpoint } }.map { $0.sourceOutpoint.lowercased() })
            .subtracting(rootSources)
        let terminalRoots = Set(rootCompletions.map { $0.sourceOutpoint.lowercased() })
        guard terminalRoots.count == rootCompletions.count, terminalRoots.isSubset(of: vanished),
              rootCompletions.allSatisfy({ ExternalVaultDiscoveryClient.validID($0.transactionID) }),
              terminalRoots.isDisjoint(with: discovered.map { $0.sourceOutpoint.lowercased() }) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        let explained = Set(discovered.map { $0.sourceOutpoint.lowercased() }).union(terminalRoots).union(lifecycleSources)
        if completeHistory && snapshot.status != .spent && !vanished.isSubset(of: explained) {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        let amounts = roots.map(\.amount) + active.compactMap(\.amountSompi)
        var total: UInt64 = 0
        for amount in amounts {
            let next = total.addingReportingOverflow(amount)
            guard !next.overflow else { throw ExternalVaultDiscoveryError.incompleteHistory }
            total = next.partialValue
        }
        let status: ProtectedVault.Status
        if !active.isEmpty { status = .pendingWithdrawal }
        else if !roots.isEmpty { status = roots.allSatisfy { ProtectedVaultStageOutput(utxo: $0).isCovenantTagged } ? .active : .incompatibleFunding }
        else if snapshot.status == .spent { status = .spent }
        else if !completions.isEmpty || !rootCompletions.isEmpty || !completedLifecycles.isEmpty { status = .spent }
        else { status = snapshot.fundingTransactionID == nil ? .localDraft : .fundingBroadcast }
        var refreshed = refreshState(for: snapshot.id)
        if completeHistory {
            var updatedInfo = info
            if let previous = refreshed.lastSuccessfulInfo, previous.network == info.network,
               previous.nodeLabel == info.nodeLabel, let reviews = previous.matureReviewOutpoints {
                let retained = reviews.filter { outpoint, block in
                    pending.contains { item in
                        item.isActive && item.pendingOutpoint == outpoint && item.pendingBlockDAAScore == block
                            && pendingUTXOs.contains { item.matches($0) }
                    }
                }
                updatedInfo.matureReviewOutpoints = retained.isEmpty ? nil : retained
                if !retained.isEmpty && updatedInfo.currentDAAScore == nil {
                    updatedInfo.currentDAAScore = previous.currentDAAScore
                }
            }
            refreshed.succeed(with: updatedInfo)
        }
        let trackedSources = completeHistory ? roots.map(\.id)
            : Array(Set(snapshot.fundingOutpoints + roots.map(\.id))).sorted()
        let saved = commit {
            vaults[index] = replacing(snapshot, status: status, fundingTransactionID: snapshot.fundingTransactionID,
                fundedAt: snapshot.fundedAt,
                approvedWithdrawalTransactionID: status == .spent ? rootCompletions.sorted { $0.sourceOutpoint < $1.sourceOutpoint }.last?.transactionID : nil,
                lockedSompi: status == .spent ? 0 : total,
                fundingOutpoints: trackedSources, covenantIDs: Array(Set(roots.compactMap(\.covenantID))).sorted(),
                pendingWithdrawals: pending, spendReceipts: receipts.isEmpty ? nil : receipts)
            if let attempt = vaults[index].fundingAttempt,
               roots.contains(where: { $0.txID.lowercased() == attempt.transactionID && $0.index == attempt.outputIndex
                   && $0.amount == attempt.amountSompi && $0.covenantID?.lowercased() == attempt.covenantID.lowercased() }) {
                vaults[index].fundingAttempt = nil
            }
            refreshStatesByVaultID[snapshot.id.uuidString] = refreshed
        }
        if saved { refreshStates[snapshot.id] = refreshed }
        return saved
    }

    func refreshAllOnChain(profileID: UUID, engine: KasSignerEngine,
                           preferences: AppPreferences, isCurrent: @escaping () -> Bool = { true }) async {
        guard isCurrent(), storageError == nil || retryStorage() else { return }
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        _ = try? await refreshCoordinator.run(key: .account(profileID), context: context) {
            for id in self.vaults(for: profileID).map(\.id) {
                try Task.checkCancellation()
                guard isCurrent(), context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { throw CancellationError() }
                _ = try? await self.refreshOnChain(id: id, engine: engine, preferences: preferences, isCurrent: isCurrent)
            }
            for id in self.timeLockedSetupDrafts(for: profileID).filter({ $0.fundingTransactionID != nil }).map(\.id) {
                try Task.checkCancellation()
                guard isCurrent(), context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { throw CancellationError() }
                _ = try? await self.refreshTimeLockedOnChain(id: id, engine: engine, preferences: preferences)
            }
            return []
        }
    }

    /// List and automatic refreshes share the same account-scoped job. Detail
    /// pages still coalesce their exact output proof with the per-vault jobs.
    func refreshProgrammableUTXOs(profile: WalletProfile, engine: KasSignerEngine,
                                 preferences: AppPreferences, isCurrent: @escaping () -> Bool = { true }) async {
        guard isCurrent(), profile.network == preferences.network.rawValue else { return }
        await refreshAllOnChain(profileID: profile.id, engine: engine, preferences: preferences, isCurrent: isCurrent)
    }

    /// Outputs come from the configured node's query for this exact saved address.
    /// Each tagged outpoint gets one independent record; existing receipts survive.
    @discardableResult
    func recordDiscoveredTimeLockedDeposits(snapshot: TimeLockedVaultSetupDraft,
                                           outputs: [WalletUTXO]) throws -> Int {
        guard timeLockedSetupDraft(id: snapshot.id) == snapshot else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        guard let address = snapshot.vaultAddress, let script = snapshot.redeemScriptHex,
              snapshot.fundingTransactionID != nil else { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard Set(outputs.map { $0.id.lowercased() }).count == outputs.count else { throw ExternalVaultDiscoveryError.incompleteHistory }
        var additions: [TimeLockedVaultSetupDraft] = []
        for output in outputs {
            // Untagged deposits remain outside the supported claim model. A
            // malformed tagged result is an explicit failure, never skipped.
            guard let covenantID = output.covenantID else { continue }
            guard output.amount > 0, output.blockDAAScore > 0,
                  ExternalVaultDiscoveryClient.validID(output.txID),
                  ExternalVaultDiscoveryClient.validID(covenantID) else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            let known = timeLockedSetupDrafts.filter {
                $0.profileID == snapshot.profileID && $0.vaultAddress?.caseInsensitiveCompare(address) == .orderedSame
                    && $0.fundingTransactionID?.caseInsensitiveCompare(output.txID) == .orderedSame
                    && ($0.fundingOutputIndex == output.index || ($0.fundingOutputIndex == nil
                        && $0.amountSompi == output.amount && $0.covenantID?.lowercased() == output.covenantID?.lowercased()))
            }
            if !known.isEmpty {
                guard known.allSatisfy({ $0.amountSompi == output.amount && $0.covenantID?.lowercased() == output.covenantID?.lowercased()
                    && $0.redeemScriptHex?.lowercased() == script.lowercased() }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
                continue
            }
            // Stable across installations whose local profile UUIDs differ.
            let digest = SHA256.hash(data: Data("time-lock-deposit:1:\(script.lowercased()):\(output.id.lowercased())".utf8))
            let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
            let breaks = [8,4,4,4,12]
            var offset = 0
            let uuidText = breaks.map { count -> String in defer { offset += count }; return String(hex.dropFirst(offset).prefix(count)) }.joined(separator: "-")
            guard let id = UUID(uuidString: uuidText),
                  !vaults.contains(where: { $0.id == id }), !setupDrafts.contains(where: { $0.id == id }),
                  !timeLockedSetupDrafts.contains(where: { $0.id == id }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            var item = snapshot.reidentified(to: id, observedAt: .now)
            item.selectedUTXOIDs = []
            item.amountSompi = output.amount
            item.amountText = (Decimal(output.amount) / Decimal(100_000_000)).description
            item.fundingTransactionID = output.txID.lowercased()
            item.fundingOutputIndex = output.index
            item.covenantID = output.covenantID?.lowercased()
            item.claimTransactionID = nil
            item.spendReceipts = nil
            item.archivedAt = nil
            item.step = .funded
            additions.append(item)
        }
        guard !additions.isEmpty else { return 0 }
        guard commit({ timeLockedSetupDrafts.append(contentsOf: additions) }) else {
            throw KasSignerEngine.EngineError.javascript("The newly discovered time-lock deposits could not be saved.")
        }
        return additions.count
    }

    @discardableResult
    func applyTimeLockedObservation(snapshot: TimeLockedVaultSetupDraft, matching: [WalletUTXO],
                                    claim: VerifiedExternalTimeLockedClaim?, info: ProtectedVaultRefreshInfo) throws -> Bool {
        guard let index = timeLockedSetupDrafts.firstIndex(where: { $0.id == snapshot.id }),
              timeLockedSetupDrafts[index] == snapshot else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        guard matching.count <= 1, (matching.isEmpty && claim != nil) || (matching.count == 1 && claim == nil) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        if !matching.isEmpty, snapshot.claimIsAwaitingAcceptance,
           postBroadcastVerificationTokens[snapshot.id] != nil {
            throw ExternalVaultDiscoveryError.claimVerificationPending
        }
        var updated = snapshot, receipts = snapshot.spendReceipts ?? []
        if let previous = snapshot.claimTransactionID,
           let source = snapshot.fundingOutpoint ?? matching.first?.id ?? claim?.sourceOutpoint,
           !receipts.contains(where: { $0.transactionID.caseInsensitiveCompare(previous) == .orderedSame }) {
            receipts.append(.init(sourceOutpoint: source, transactionID: previous, kind: .timeClaim))
        }
        if let output = matching.first {
            guard output.txID.caseInsensitiveCompare(snapshot.fundingTransactionID ?? "") == .orderedSame,
                  snapshot.fundingOutputIndex == nil || snapshot.fundingOutputIndex == output.index,
                  output.amount == snapshot.amountSompi, output.covenantID?.lowercased() == snapshot.covenantID?.lowercased() else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            updated.fundingOutputIndex = output.index
            VaultSpendReceipt.invalidate(source: output.id, in: &receipts, at: info.checkedAt)
            updated.claimTransactionID = nil; updated.step = .funded
        } else if let claim {
            guard ExternalVaultDiscoveryClient.validID(claim.transactionID),
                  claim.sourceOutpoint.split(separator: ":").first?.lowercased() == snapshot.fundingTransactionID?.lowercased(),
                  let suffix = claim.sourceOutpoint.split(separator: ":").last, let outputIndex = UInt32(suffix),
                  snapshot.fundingOutputIndex == nil || snapshot.fundingOutputIndex == outputIndex else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            updated.fundingOutputIndex = outputIndex; updated.claimTransactionID = claim.transactionID; updated.step = .spent
            VaultSpendReceipt.observe(.init(sourceOutpoint: claim.sourceOutpoint, transactionID: claim.transactionID, kind: .timeClaim), in: &receipts)
        }
        updated.spendReceipts = receipts.isEmpty ? nil : receipts
        updated.fundingAttempt = nil
        var refreshed = refreshState(for: snapshot.id); refreshed.succeed(with: info)
        let saved = commit { timeLockedSetupDrafts[index] = updated; refreshStatesByVaultID[snapshot.id.uuidString] = refreshed }
        if saved { refreshStates[snapshot.id] = refreshed }
        return saved
    }

    func refreshTimeLockedOnChain(id: UUID, engine: KasSignerEngine,
                                  preferences: AppPreferences, fresh: Bool = false,
                                  isCurrent: @escaping @MainActor () -> Bool = { true }) async throws -> [WalletUTXO] {
        let selectedNetwork = preferences.network
        let requestedContext = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        return try await refreshCoordinator.run(key: .timeLocked(id), context: requestedContext, fresh: fresh) {
            guard isCurrent(), requestedContext == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { throw CancellationError() }
            guard self.storageError == nil || self.retryStorage() else {
                throw KasSignerEngine.EngineError.javascript(self.storageError ?? "Vault storage is unavailable.")
            }
            guard let snapshot = self.timeLockedSetupDraft(id: id) else { return [] }
            guard let address = snapshot.vaultAddress, address.hasPrefix(preferences.network.addressPrefix),
                  let fundingID = snapshot.fundingTransactionID, let amount = snapshot.amountSompi,
                  let covenantID = snapshot.covenantID else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
            let node = preferences.nodeConfiguration
            var state = self.refreshState(for: id)
            let label = ProtectedVaultNodeLabel.make(preferences: preferences)
            let startedAt = Date()
            state.begin(at: startedAt, network: preferences.network.title, nodeLabel: label)
            self.setRefreshState(state, for: id)
            do {
                async let score = engine.getTestnet10DAAScore(nodeConfiguration: node)
                let result = try await engine.syncAddress(address, nodeConfiguration: node)
                let currentDAA = try await score
                try Task.checkCancellation()
                guard isCurrent(), context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else {
                    throw ExternalVaultDiscoveryError.changedDuringRefresh
                }
                try self.recordDiscoveredTimeLockedDeposits(snapshot: snapshot, outputs: result.utxos)
                let matching = result.utxos.filter {
                    $0.txID.caseInsensitiveCompare(fundingID) == .orderedSame
                        && (snapshot.fundingOutputIndex == nil || $0.index == snapshot.fundingOutputIndex)
                        && $0.amount == amount && $0.covenantID?.caseInsensitiveCompare(covenantID) == .orderedSame
                }
                guard matching.count <= 1 else { throw ExternalVaultDiscoveryError.incompleteHistory }
                var claim: VerifiedExternalTimeLockedClaim?
                if matching.isEmpty {
                    claim = try await ExternalVaultDiscoveryClient(network: selectedNetwork, cachedBody: { transactionID in
                        try await self.cachedHistoryBody(id: transactionID, profileID: snapshot.profileID, engine: engine)
                    }, fetchBody: { transactionID, blocks in
                        try await self.fetchAndSaveHistoryBody(id: transactionID, blocks: blocks, profileID: snapshot.profileID, engine: engine, node: node)
                    }).discoverTimeLockedClaim(draft: snapshot, verify: { parent, spend, transactionID, blockHash in
                        try await engine.verifyExternalTimeLockedClaim(draft: snapshot, parent: parent, spend: spend,
                            transactionID: transactionID, blockHash: blockHash, nodeConfiguration: node)
                    })
                    guard claim != nil else {
                        throw snapshot.claimIsAwaitingAcceptance
                            ? ExternalVaultDiscoveryError.claimVerificationPending : ExternalVaultDiscoveryError.incompleteHistory
                    }
                }
                try Task.checkCancellation()
                guard isCurrent(), context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                      let index = self.timeLockedSetupDrafts.firstIndex(where: { $0.id == id }),
                      self.timeLockedSetupDrafts[index] == snapshot else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
                guard try self.applyTimeLockedObservation(snapshot: snapshot, matching: matching, claim: claim,
                    info: .init(checkedAt: .now, network: preferences.network.title, nodeLabel: label, currentDAAScore: currentDAA)) else {
                    throw KasSignerEngine.EngineError.javascript("The refreshed vault data could not be saved.")
                }
                return matching
            } catch {
                if !Task.isCancelled, context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) {
                    var failed = self.refreshState(for: id)
                    failed.fail(message: VaultRefreshFailure.message(error, storageError: self.storageError))
                    self.setRefreshState(failed, for: id)
                } else {
                    self.interruptRefresh(id: id, startedAt: startedAt)
                }
                throw error
            }
        }
    }

    @discardableResult
    private func update(id: UUID, transform: (ProtectedVault) -> ProtectedVault) -> Bool {
        guard let index = vaults.firstIndex(where: { $0.id == id }) else { return false }
        return commit { vaults[index] = transform(vaults[index]) }
    }

    private func replacing(_ vault: ProtectedVault, status: ProtectedVault.Status,
                           fundingTransactionID: String?, fundedAt: Date?,
                           approvedWithdrawalTransactionID: String? = nil,
                           lockedSompi: UInt64?, fundingOutpoints: [String],
                           covenantIDs: [String],
                           pendingWithdrawals: [ProtectedVault.PendingWithdrawal]? = nil,
                           spendReceipts: [VaultSpendReceipt]? = nil) -> ProtectedVault {
        var replacement = ProtectedVault(id: vault.id, profileID: vault.profileID, name: vault.name, amount: vault.amount,
            usesSendMaxFunding: vault.usesSendMaxFunding,
            approvedAddresses: vault.approvedAddresses,
            recoveryAddress: vault.recoveryAddress, recoveryPath: vault.recoveryPath,
            delayDays: vault.delayDays,
            delayHours: vault.delayHours, delayMinutes: vault.delayMinutes,
            ownerDerivationIndex: vault.ownerDerivationIndex, ownerPublicKey: vault.ownerPublicKey,
            redeemScriptHex: vault.redeemScriptHex, vaultAddress: vault.vaultAddress,
            createdAt: vault.createdAt, status: status,
            fundingTransactionID: fundingTransactionID,
            approvedWithdrawalTransactionID: approvedWithdrawalTransactionID ?? vault.approvedWithdrawalTransactionID,
            fundedAt: fundedAt,
            lockedSompi: lockedSompi, fundingOutpoints: fundingOutpoints,
            covenantIDs: covenantIDs,
            pendingWithdrawals: pendingWithdrawals ?? vault.pendingWithdrawals,
            archivedAt: vault.archivedAt, scriptVersion: vault.scriptVersion,
            spendReceipts: spendReceipts ?? vault.spendReceipts)
        replacement.fundingPreferences = vault.fundingPreferences
        replacement.fundingAttempt = vault.fundingAttempt
        return replacement
    }

    private func adoptLoadedState(_ saved: ProtectedVaultPersistentState) throws {
        lastKnownDiskState = try canonicalState(saved)
        vaults = saved.vaults
        setupDrafts = saved.setupDrafts
        timeLockedSetupDrafts = saved.timeLockedSetupDrafts ?? []
        lastOpenedAtByItemKey = saved.lastOpenedAtByItemKey
        if let data = defaults.data(forKey: lastOpenedStorageKey),
           let recentDates = try? JSONDecoder().decode([String: Date].self, from: data) {
            for (key, date) in recentDates where date > (lastOpenedAtByItemKey[key] ?? .distantPast) {
                lastOpenedAtByItemKey[key] = date
            }
        }
        walletFingerprintsByProfileID = saved.walletFingerprintsByProfileID
        refreshStatesByVaultID = saved.refreshStatesByVaultID ?? [:]
        historyBodiesByProfileID = saved.historyBodiesByProfileID ?? [:]
        var restoredRefreshStates: [UUID: ProtectedVaultRefreshState] = [:]
        for (key, savedState) in refreshStatesByVaultID {
            guard let id = UUID(uuidString: key) else { continue }
            var state = savedState
            if state.isRefreshing { state.markInterrupted() }
            restoredRefreshStates[id] = state
        }
        refreshStates = restoredRefreshStates
        refreshStatesByVaultID = Dictionary(uniqueKeysWithValues: refreshStates.map { ($0.key.uuidString, $0.value) })
    }

    private func load() {
        do {
            if let saved = try protectedStorage.loadIfPresent(
                ProtectedVaultPersistentState.self, fileName: protectedFileName
            ) {
                guard saved.version == 1 else {
                    storageError = "This vault registry version is not supported. Its file was left intact."
                    return
                }
                try adoptLoadedState(saved)
                startupReadPending = false
                storageError = nil
                canRetryStorage = false
                return
            }
        } catch {
            startupReadPending = error is ProtectedWalletStorage.ReadFailure
            canRetryStorage = startupReadPending
            storageError = startupReadPending
                ? error.localizedDescription
                : "The protected vault registry could not be decoded. Its file was left intact."
            return
        }
        do {
            if let data = defaults.data(forKey: storageKey) {
                vaults = try JSONDecoder().decode([ProtectedVault].self, from: data)
            }
            if let data = defaults.data(forKey: setupDraftStorageKey) {
                setupDrafts = try JSONDecoder().decode([ProtectedVaultSetupDraft].self, from: data)
            }
            if let data = defaults.data(forKey: lastOpenedStorageKey) {
                lastOpenedAtByItemKey = try JSONDecoder().decode([String: Date].self, from: data)
            }
        } catch {
            storageError = "Legacy vault data could not be decoded. It was left intact: \(error.localizedDescription)"
            vaults = []
            setupDrafts = []
            lastOpenedAtByItemKey = [:]
            return
        }
        guard persist() else { return }
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: setupDraftStorageKey)
        defaults.removeObject(forKey: lastOpenedStorageKey)
    }

    @discardableResult
    private func commit(_ change: () -> Void) -> Bool {
        guard storageError == nil else { return false }
        let previousState = try? canonicalState(persistentState)
        let previousVaults = vaults
        let previousDrafts = setupDrafts
        let previousTimeLockedDrafts = timeLockedSetupDrafts
        let previousDates = lastOpenedAtByItemKey
        let previousFingerprints = walletFingerprintsByProfileID
        let previousRefreshStates = refreshStatesByVaultID
        let previousHistory = historyBodiesByProfileID
        change()
        guard persist() else {
            if let previousState { failedWriteStates.append(previousState) }
            vaults = previousVaults
            setupDrafts = previousDrafts
            timeLockedSetupDrafts = previousTimeLockedDrafts
            lastOpenedAtByItemKey = previousDates
            walletFingerprintsByProfileID = previousFingerprints
            refreshStatesByVaultID = previousRefreshStates
            historyBodiesByProfileID = previousHistory
            return false
        }
        return true
    }

    private var persistentState: ProtectedVaultPersistentState {
        ProtectedVaultPersistentState(
            vaults: vaults, setupDrafts: setupDrafts,
            timeLockedSetupDrafts: timeLockedSetupDrafts,
            lastOpenedAtByItemKey: lastOpenedAtByItemKey,
            walletFingerprintsByProfileID: walletFingerprintsByProfileID,
            refreshStatesByVaultID: refreshStatesByVaultID, historyBodiesByProfileID: historyBodiesByProfileID)
    }

    private func canonicalState(_ state: ProtectedVaultPersistentState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    /// A write may reach disk before a metadata/read-back error. Accept only
    /// known before/after snapshots; never overwrite an unknown registry.
    @discardableResult
    func retryStorage() -> Bool {
        guard storageError != nil else { return true }
        guard canRetryStorage else { return false }
        if startupReadPending {
            do {
                guard let saved = try protectedStorage.loadIfPresent(ProtectedVaultPersistentState.self, fileName: protectedFileName) else {
                    storageError = "The vault registry is missing. Recovery stopped without creating or replacing its file."
                    return false
                }
                guard saved.version == 1 else {
                    canRetryStorage = false
                    storageError = "This vault registry version is not supported. Its file was left intact."
                    return false
                }
                try adoptLoadedState(saved)
                startupReadPending = false
                storageError = nil
                canRetryStorage = false
                return true
            } catch {
                canRetryStorage = error is ProtectedWalletStorage.ReadFailure
                storageError = canRetryStorage ? error.localizedDescription : "The vault registry could not be decoded. Its file was left intact."
                return false
            }
        }
        do {
            if let saved = try protectedStorage.loadIfPresent(ProtectedVaultPersistentState.self, fileName: protectedFileName) {
                guard saved.version == 1, failedWriteStates.contains(try canonicalState(saved)) else {
                    storageError = "The saved vault registry changed unexpectedly. It was left intact. Reopen the app to reload it."
                    canRetryStorage = false
                    return false
                }
                lastKnownDiskState = try canonicalState(saved)
                vaults = saved.vaults
                setupDrafts = saved.setupDrafts
                timeLockedSetupDrafts = saved.timeLockedSetupDrafts ?? []
                let recentDates = lastOpenedAtByItemKey
                lastOpenedAtByItemKey = saved.lastOpenedAtByItemKey
                for (key, date) in recentDates where date > (lastOpenedAtByItemKey[key] ?? .distantPast) {
                    lastOpenedAtByItemKey[key] = date
                }
                walletFingerprintsByProfileID = saved.walletFingerprintsByProfileID
                refreshStatesByVaultID = saved.refreshStatesByVaultID ?? [:]
                historyBodiesByProfileID = saved.historyBodiesByProfileID ?? [:]
                refreshStates = Dictionary(uniqueKeysWithValues: refreshStatesByVaultID.compactMap { key, value in
                    UUID(uuidString: key).map { ($0, value) }
                })
            } else if failedWriteHadFile {
                storageError = "The saved vault registry is missing. Recovery stopped to protect the existing vault records."
                return false
            }
            return persist()
        } catch {
            storageError = "The vault registry could not be reloaded for recovery. Unlock the device and retry. Its file was left intact."
            return false
        }
    }

    private func persist() -> Bool {
        let state = persistentState
        let hadFile = lastKnownDiskState != nil || protectedStorage.contains(fileName: protectedFileName)
        do {
            try protectedStorage.saveVerified(state, fileName: protectedFileName)
            storageError = nil
            canRetryStorage = false
            failedWriteStates = []
            lastKnownDiskState = try? canonicalState(state)
            defaults.removeObject(forKey: lastOpenedStorageKey)
            return true
        } catch {
            failedWriteHadFile = hadFile
            failedWriteStates = (try? canonicalState(state)).map { [$0] } ?? []
            if let lastKnownDiskState { failedWriteStates.append(lastKnownDiskState) }
            canRetryStorage = !failedWriteStates.isEmpty
            storageError = "The vault registry could not be saved. " + error.localizedDescription
            return false
        }
    }

    private func lastOpenedItemKey(id: UUID, profileID: UUID) -> String {
        "\(profileID.uuidString):\(id.uuidString)"
    }
}
