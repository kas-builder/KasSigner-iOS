import Foundation

private final class ResolverHTTP: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var blockCalls = 0
    private static var transactionCalls = 0
    private static var mode = "accepted"
    static func reset(mode: String = "accepted") {
        lock.lock(); defer { lock.unlock() }
        blockCalls = 0; transactionCalls = 0; self.mode = mode
    }
    static var requests: Int { lock.lock(); defer { lock.unlock() }; return blockCalls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let block = request.url!.path.hasPrefix("/blocks/")
        Self.lock.lock()
        if block { Self.blockCalls += 1 } else { Self.transactionCalls += 1 }
        let mode = Self.mode, attempt = Self.transactionCalls
        Self.lock.unlock()
        let hash = String(repeating: "a", count: 64)
        let prefix = request.url!.host == "api.kaspa.org" ? "kaspa:" : "kaspatest:"
        var object: [String: Any] = block
            ? ["header": ["blueScore": "100"], "verboseData": ["hash": hash]]
            : ["transaction_id": request.url!.lastPathComponent, "is_accepted": true,
               "accepting_block_hash": hash, "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID,
               "inputs": NSNull(), "block_time": 1000,
               "outputs": [["amount": 1000, "script_public_key_address": prefix + "qqqqqqqqq"]]]
        var status = 200
        if !block, mode != "accepted" {
            object["is_accepted"] = false
            if mode == "unknown" || (mode == "negative-then-unknown" && attempt >= 2) {
                object.removeValue(forKey: "is_accepted")
            }
            if mode == "negative-then-error" && attempt >= 2 { status = 503 }
            if mode == "unknown-type" { object.removeValue(forKey: "subnetwork_id"); object["inputs"] = [Any]() }
            if mode == "negative-then-accepted" && attempt >= 2 {
                object["is_accepted"] = true; object["accepting_block_blue_score"] = 100
            }
        }
        let responseStatus = status
        let bytes = try! JSONSerialization.data(withJSONObject: object)
        DispatchQueue.global().asyncAfter(deadline: .now() + (block ? 0.03 : 0)) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: responseStatus,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct ConfirmationReconciliationChecks {
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResolverHTTP.self]
        let session = URLSession(configuration: config)
        for network in KaspaNetwork.allCases {
            let profile = WalletProfile(name: "Saved mining", kpub: "fixture", network: network.rawValue,
                receiveAddresses: [network.addressPrefix + "qqqqqqqqq"])
            let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
                .appending(path: "ConfirmationResolver-" + UUID().uuidString))
            let wallet = WalletStore(profile, storage: storage)
            let unresolved = (0..<12).map { index in
                WalletTransaction(profileID: profile.id, transactionID: String(format: "%064x", index + 1),
                    destination: "Coinbase or unknown source", amountSompi: 1000, feeSompi: 0,
                    broadcastAt: Date(timeIntervalSince1970: 1), direction: .received, status: .confirmed,
                    reportedAcceptance: true)
            }
            precondition(wallet.mergeSyncedTransactions(unresolved, profileID: profile.id))
            precondition(wallet.pendingTransactions.count == 12)
            let client = TransactionHistoryClient(session: session, pause: { _ in })
            let service = WalletSyncService(profile: profile, client: client,
                checkpoints: TransactionHistoryCheckpointStore(storage: storage))
            ResolverHTTP.reset()
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet)
            precondition(wallet.pendingTransactions.count == 4, "Resolver exceeded or failed its eight-transaction budget")
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet)
            precondition(wallet.pendingTransactions.isEmpty && wallet.transactions.count == 12)
            precondition(wallet.transactions.allSatisfy { $0.acceptingBlockBlueScore == 100 && $0.confirmationPresentation(currentBlueScore: 350) == .confirmed })
            precondition(ResolverHTTP.requests == 1, "Shared accepting block was fetched for every reward")
            let saved = try storage.loadIfPresent([WalletTransaction].self, fileName: "worker-history.json")!
            precondition(saved.allSatisfy { !$0.requiresAcceptanceResolution && $0.amountSompi == 1000 })

            // A late block response must not update a different selected account.
            let lateStore = WalletStore(profile, storage: storage)
            precondition(lateStore.mergeSyncedTransactions([unresolved[0]], profileID: profile.id))
            let late = WalletSyncService(profile: profile,
                client: TransactionHistoryClient(session: session, pause: { _ in }),
                checkpoints: TransactionHistoryCheckpointStore(storage: storage))
            ResolverHTTP.reset()
            let work = Task { await late.reconcilePendingTransactions(profile: profile, walletStore: lateStore) }
            while ResolverHTTP.requests == 0 { await Task.yield() }
            lateStore.selectedProfileID = UUID()
            await work.value
            precondition(lateStore.transactions[0].acceptingBlockBlueScore == nil && lateStore.pendingTransactions.count == 1)
            for mode in ["both-negative", "negative-then-unknown", "negative-then-error", "unknown", "unknown-type", "negative-then-accepted"] {
                let records = WalletStore(profile, storage: storage)
                // A pre-upgrade cached reward has no stored coinbase identity.
                let legacy = WalletTransaction(profileID: profile.id, transactionID: String(repeating: "f", count: 64),
                    destination: "Coinbase or unknown source", amountSompi: 1000, feeSompi: 0,
                    broadcastAt: Date(timeIntervalSince1970: 1), direction: .received, status: .checking,
                    reportedAcceptance: false)
                precondition(records.mergeSyncedTransactions([legacy], profileID: profile.id))
                let checker = WalletSyncService(profile: profile,
                    client: TransactionHistoryClient(session: session, pause: { _ in }),
                    checkpoints: TransactionHistoryCheckpointStore(storage: storage))
                ResolverHTTP.reset(mode: mode)
                await checker.reconcilePendingTransactions(profile: profile, walletStore: records)
                let row = records.transactions[0]
                precondition(records.transactions.count == 1 && row.amountSompi == legacy.amountSompi,
                    "Status presentation removed a record or changed its value")
                if mode == "both-negative" {
                    precondition(row.isCoinbase && row.acceptanceVerification?.accepted == false)
                    precondition(row.confirmationPresentation(currentBlueScore: nil) == .notAccepted)
                    precondition(row.confirmationPresentation(currentBlueScore: 999999) == .notAccepted)
                    let persisted = try storage.loadIfPresent([WalletTransaction].self, fileName: "worker-history.json")!
                    precondition(persisted[0].isCoinbase && persisted[0].confirmationPresentation(currentBlueScore: nil) == .notAccepted)
                    precondition(row.preservingID(UUID()).isCoinbase)
                    let stale = WalletTransaction(profileID: profile.id, transactionID: row.transactionID,
                        destination: row.destination, amountSompi: row.amountSompi, feeSompi: 0,
                        broadcastAt: row.broadcastAt, direction: .received, status: .confirmed,
                        acceptingBlockBlueScore: 100, reportedAcceptance: true, isCoinbase: true)
                    precondition(stale.preservingAcceptance(from: row) == row)
                    precondition(row.mergingCachedRecord(stale) == row)
                    var oldJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as! [String: Any]
                    oldJSON.removeValue(forKey: "isCoinbase")
                    let unknownType = try JSONDecoder().decode(WalletTransaction.self,
                        from: JSONSerialization.data(withJSONObject: oldJSON))
                    precondition(!unknownType.isCoinbase && unknownType.confirmationPresentation(currentBlueScore: nil) == .checking)
                    // A later fresh acceptance can legitimately change the red status.
                    ResolverHTTP.reset()
                    await checker.reconcilePendingTransactions(profile: profile, walletStore: records, force: true)
                    precondition(records.transactions[0].confirmationPresentation(currentBlueScore: 350) == .confirmed)
                } else if mode == "negative-then-accepted" {
                    precondition(row.isCoinbase && row.confirmationPresentation(currentBlueScore: 350) == .confirmed)
                } else {
                    precondition(row.confirmationPresentation(currentBlueScore: 999999) == .checking,
                        "An unresolved or unidentified transaction was labelled Not accepted")
                }
            }
            print("PASS \(network.rawValue): metadata repair, verified unaccepted reward status, visible/durable records, unresolved safety, reacceptance and account-switch safety")
        }
        session.invalidateAndCancel()
    }
}
