import Foundation

@main struct PendingImportUTXOChecks {
    @MainActor static func main() async throws {
        for network in KaspaNetwork.allCases {
            let preferences = AppPreferences(); preferences.network = network
            let wallet = WalletStore(); wallet.activeNetwork = network
            let engine = KasSignerEngine(), service = Service()
            let prefix = network == .mainnet ? "kaspa:" : "kaspatest:"
            let pending = WalletProfile(name: "Mining", kpub: "public-fixture", network: network.rawValue,
                receiveAddresses: (0..<80).map { prefix + "receive\($0)" },
                changeAddresses: (0..<80).map { prefix + "change\($0)" }, requiresInitialDiscovery: true)
            wallet.pendingImportedProfile = pending; wallet.selectedProfileID = pending.id
            service.activeProfileID = pending.id; service.activeNetwork = network
            let expected = WalletSyncPayload(balance: WalletBalanceInfo(totalSompi: 12345, totalKas: 0.00012345,
                utxoCount: 1, fundedAddresses: 1, fundedReceiveIndices: [0], fundedChangeIndices: []),
                utxos: [WalletUTXO(txID: String(repeating: "a", count: 64), index: 0, amount: 12345,
                    scriptPublicKey: [], blockDAAScore: 100, covenantID: nil)],
                nodeURL: "wss://fixture.invalid", resolverName: "fixture", syncedAt: Date().timeIntervalSince1970)
            var calls = 0
            service.walletSyncOverride = { _, _ in calls += 1; return expected }
            let (payload, discovered, _) = try await service.syncWithAddressDiscovery(profile: pending,
                walletStore: wallet, engine: engine, preferences: preferences, needsFreshPass: false)
            precondition(payload == expected && calls == 1)
            precondition(discovered.nextReceiveIndex == 1 && discovered.requiresInitialDiscovery)
            precondition(wallet.profiles.isEmpty && wallet.updates == 0 && wallet.pendingImportedProfile == pending)
            // The import stays pending until the caller commits the complete result.
            // Saved accounts still refresh through the same production method.
            wallet.profiles = [pending]; wallet.pendingImportedProfile = nil
            _ = try await service.syncWithAddressDiscovery(profile: pending, walletStore: wallet,
                engine: engine, preferences: preferences, needsFreshPass: true)
            precondition(calls == 2)
            // A removed import or a changed network cannot pass the safety gate.
            wallet.profiles = []; wallet.pendingImportedProfile = nil
            do {
                _ = try await service.syncWithAddressDiscovery(profile: pending, walletStore: wallet,
                    engine: engine, preferences: preferences, needsFreshPass: true)
                preconditionFailure("Removed import must be rejected")
            } catch is CancellationError { precondition(calls == 2) }
            wallet.pendingImportedProfile = pending
            preferences.network = network == .mainnet ? .testnet10 : .mainnet
            do {
                _ = try await service.syncWithAddressDiscovery(profile: pending, walletStore: wallet,
                    engine: engine, preferences: preferences, needsFreshPass: true)
                preconditionFailure("Wrong network must be rejected")
            } catch is CancellationError { precondition(calls == 2) }
            preferences.network = network
            var continuation: CheckedContinuation<WalletSyncPayload, Never>?
            service.walletSyncOverride = { _, _ in
                calls += 1
                return await withCheckedContinuation { continuation = $0 }
            }
            let inFlight = Task {
                try await service.syncWithAddressDiscovery(profile: pending, walletStore: wallet,
                    engine: engine, preferences: preferences, needsFreshPass: true)
            }
            while continuation == nil { await Task.yield() }
            wallet.pendingImportedProfile = nil
            continuation?.resume(returning: expected)
            do {
                _ = try await inFlight.value
                preconditionFailure("A cancelled import cannot accept a late UTXO response")
            } catch is CancellationError { precondition(calls == 3 && wallet.updates == 0) }
            print("PASS \(network.rawValue): pending import reaches node, saved-account refresh retained, no premature save, removed/wrong-network accounts and late cancelled-import responses blocked")
        }
    }
}
