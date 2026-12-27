import Foundation

private final class BadgeFileManager: FileManager, @unchecked Sendable {
    var writes = 0
    var failWrites = false
    override func createDirectory(at url: URL, withIntermediateDirectories flag: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        writes += 1
        if failWrites { throw CocoaError(.fileWriteNoPermission) }
        try super.createDirectory(at: url, withIntermediateDirectories: flag, attributes: attributes)
    }
}

@main struct BulkUTXOStatusChecks {
    @MainActor static func main() throws {
        for network in ["mainnet", "testnet-10"] {
            let manager = BadgeFileManager()
            let storage = ProtectedWalletStorage(fileManager: manager, directoryURL: FileManager.default.temporaryDirectory
                .appending(path: "BulkBadges-" + UUID().uuidString))
            let defaults = UserDefaults(suiteName: "BulkBadges-" + UUID().uuidString)!
            let store = UTXOCoinControlStore(protectedStorage: storage, defaults: defaults)
            let profile = WalletProfile(name: "Active", kpub: "public-fixture", network: network)
            let other = WalletProfile(name: "Other", kpub: "other-public-fixture", network: network)
            let opposite = WalletProfile(name: "Opposite", kpub: profile.kpub, network: network == "mainnet" ? "testnet-10" : "mainnet")
            func coin(_ index: Int) -> WalletUTXO {
                WalletUTXO(txID: String(format: "%064x", index + 1), index: 0, amount: UInt64(index + 1),
                    scriptPublicKey: [], blockDAAScore: 100, covenantID: nil)
            }
            let outputs = (0..<70).map(coin)
            let spent = coin(100)
            store.activate(profile: other)
            store.setKYCStatus(.nonKYC, for: outputs[0])
            store.activate(profile: opposite)
            store.setKYCStatus(.nonKYC, for: outputs[0])
            store.activate(profile: profile)
            store.applyDefaultKYCStatus(to: outputs, defaultStatus: nil)
            store.setLabel("Keep output label", for: outputs[0])
            store.setLabel("Keep transaction label", forTransactionID: outputs[0].txID)
            store.setKYCStatus(.nonKYC, for: spent)
            _ = store.toggle(outputs[0])
            let selected = store.selectedOutpoints
            manager.writes = 0
            precondition(store.setKYCStatus(.kyc, for: outputs, profile: profile))
            precondition(manager.writes == 1, "Mark All performed one file write per output")
            precondition(outputs.allSatisfy { store.kycStatus(for: $0) == .kyc }, "Mark All was capped by the coin-selection limit")
            precondition(store.label(for: outputs[0]) == "Keep output label")
            precondition(store.label(forTransactionID: outputs[0].txID) == "Keep transaction label")
            precondition(store.kycStatus(for: spent) == .nonKYC && store.selectedOutpoints == selected)
            manager.writes = 0
            precondition(store.setKYCStatus(.kyc, for: outputs, profile: profile) && manager.writes == 0)
            precondition(store.setKYCStatus(.nonKYC, for: outputs, profile: profile))
            precondition(outputs.allSatisfy { store.kycStatus(for: $0) == .nonKYC })
            precondition(store.setKYCStatus(nil, for: outputs, profile: profile))
            store.applyDefaultKYCStatus(to: outputs, defaultStatus: .kyc)
            precondition(outputs.allSatisfy { store.kycStatus(for: $0) == nil }, "Defaults overwrote deliberate Unassigned choices")
            let reopened = UTXOCoinControlStore(protectedStorage: storage, defaults: defaults)
            reopened.activate(profile: profile)
            reopened.applyDefaultKYCStatus(to: outputs, defaultStatus: .kyc)
            precondition(outputs.allSatisfy { reopened.kycStatus(for: $0) == nil })
            precondition(reopened.kycStatus(for: spent) == .nonKYC && reopened.label(for: outputs[0]) == "Keep output label")
            precondition(!store.setKYCStatus(.kyc, for: outputs, profile: other))
            precondition(!store.setKYCStatus(.kyc, for: outputs, profile: opposite))
            manager.failWrites = true
            precondition(!store.setKYCStatus(.kyc, for: outputs, profile: profile))
            precondition(outputs.allSatisfy { store.kycStatus(for: $0) == nil } && store.persistenceAlert != nil)
            manager.failWrites = false
            reopened.activate(profile: other)
            precondition(reopened.kycStatus(for: outputs[0]) == .nonKYC)
            reopened.activate(profile: opposite)
            precondition(reopened.kycStatus(for: outputs[0]) == .nonKYC)
            print("PASS \(network): all 70 outputs marked in one save, status persistence and Unassigned defaults, unchanged labels/selection/spent badges, wallet/network isolation and failed-save safety")
        }
    }
}
