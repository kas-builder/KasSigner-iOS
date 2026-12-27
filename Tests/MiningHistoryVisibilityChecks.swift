import Foundation

private final class IdentityHTTP: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var identities: [String: String] = [:]
    private static var calls: [URLRequest] = []
    private static var mode = "normal"
    static func setup(_ values: [String: String], mode: String = "normal") {
        lock.lock(); defer { lock.unlock() }; identities = values; calls = []; self.mode = mode
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private func body() -> Data {
        if let value = request.httpBody { return value }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }; result.append(buffer, count: count)
        }
        return result
    }
    override func startLoading() {
        let ids = (try! JSONSerialization.jsonObject(with: body()) as! [String: [String]])["transactionIds"]!
        Self.lock.lock(); let identities = Self.identities, mode = Self.mode; Self.calls.append(request); Self.lock.unlock()
        let rows = ids.compactMap { id -> [String: String]? in
            guard let type = identities[id] else { return nil }
            return ["transaction_id": id, "subnetwork_id": type]
        }
        let bytes = try! JSONSerialization.data(withJSONObject: rows)
        DispatchQueue.global().asyncAfter(deadline: .now() + (mode == "delayed" ? 0.05 : 0)) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct MiningHistoryVisibilityChecks {
    @MainActor static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(20)) }
        preconditionFailure("Identity classification did not finish")
    }
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [IdentityHTTP.self]
        let session = URLSession(configuration: config)
        for network in KaspaNetwork.allCases {
            let address = network.addressPrefix + "qqqqqqqqq"
            let profile = WalletProfile(name: "Mining", kpub: "fixture", network: network.rawValue, receiveAddresses: [address])
            let client = TransactionHistoryClient(session: session, pause: { _ in })
            func row(_ id: Int, coinbase: Bool = false, score: UInt64? = nil,
                     accepted: Bool? = nil, local: Bool = false) -> WalletTransaction {
                WalletTransaction(profileID: profile.id, transactionID: String(format: "%064x", id),
                    destination: "Coinbase or unknown source", amountSompi: 1000, feeSompi: 0,
                    broadcastAt: .distantPast, direction: local ? .sent : .received,
                    status: local ? .pending : .checking, acceptingBlockBlueScore: score,
                    isLocallyBroadcast: local, reportedAcceptance: accepted, isCoinbase: coinbase)
            }
            let accepted = row(1, coinbase: true, score: 100, accepted: true)
            precondition(accepted.isVisibleInTransactionHistory(currentBlueScore: 350))
            precondition(!accepted.isVisibleInTransactionHistory(currentBlueScore: 349))
            precondition(!accepted.isVisibleInTransactionHistory(currentBlueScore: nil))
            precondition(!row(2, coinbase: true, accepted: false).isVisibleInTransactionHistory(currentBlueScore: 999999))
            precondition(!row(3, coinbase: true).isVisibleInTransactionHistory(currentBlueScore: 999999))
            precondition(!accepted.verifyingAcceptance(false).isVisibleInTransactionHistory(currentBlueScore: 999999))
            precondition(row(4).isVisibleInTransactionHistory(currentBlueScore: nil), "Ordinary unresolved receive was hidden")
            precondition(row(5, local: true).isVisibleInTransactionHistory(currentBlueScore: nil), "Ordinary pending send was hidden")

            // Mixed-miner coinbase outputs show only this wallet's actual share.
            let reward = IndexedTransaction(transactionID: String(repeating: "f", count: 64), blockTime: 1000,
                isAccepted: true, acceptingBlockBlueScore: 100, inputs: [], outputs: [
                    IndexedTransactionOutput(amount: 10, scriptPublicKeyAddress: address),
                    IndexedTransactionOutput(amount: 10000, scriptPublicKeyAddress: "external")
                ], subnetworkID: IndexedTransaction.coinbaseSubnetworkID)
            let own = client.mapTransactions([reward], profileID: profile.id, receiveAddresses: [address], changeAddresses: [])
            precondition(own.count == 1 && own[0].amountSompi == 10 && own[0].isVisibleInTransactionHistory(currentBlueScore: 350))
            precondition(client.mapTransactions([reward], profileID: profile.id, receiveAddresses: ["other-wallet"], changeAddresses: []).isEmpty)

            let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory.appending(path: "MiningVisibility-" + UUID().uuidString))
            let wallet = WalletStore(profile, storage: storage)
            let legacy = (10..<280).map { row($0) }
            let normal = row(280)
            let pending = row(281, local: true)
            precondition(wallet.mergeSyncedTransactions(legacy + [normal, pending], profileID: profile.id))
            var metadata = Dictionary(uniqueKeysWithValues: legacy.map { ($0.transactionID, IndexedTransaction.coinbaseSubnetworkID) })
            metadata[normal.transactionID] = String(repeating: "00", count: 20)
            IdentityHTTP.setup(metadata)
            let service = WalletSyncService(profile: profile, client: client, checkpoints: TransactionHistoryCheckpointStore(storage: storage))
            service.scheduleCoinbaseClassification(profile: profile, walletStore: wallet)
            try await wait { service.coinbaseClassificationRun == nil }
            precondition(IdentityHTTP.requests.count == 3)
            precondition(wallet.historyWrites == 1, "Identity backfill repeatedly rewrote the entire history")
            precondition(wallet.transactions.count == 272, "Filtering deleted wallet history")
            precondition(wallet.transactions.filter(\.isCoinbase).count == 270)
            let shown = wallet.transactions.filter { $0.isVisibleInTransactionHistory(currentBlueScore: 350) }
            precondition(Set(shown.map(\.transactionID)) == [normal.transactionID, pending.transactionID])
            let saved = try storage.loadIfPresent([WalletTransaction].self, fileName: "worker-history.json")!
            precondition(saved.filter(\.isCoinbase).count == 270)
            service.scheduleCoinbaseClassification(profile: profile, walletStore: wallet)
            try await wait { service.coinbaseClassificationRun == nil }
            precondition(IdentityHTTP.requests.count == 3, "Known identity metadata was repeatedly fetched")
            for request in IdentityHTTP.requests {
                precondition(request.httpMethod == "POST" && request.url!.path == "/transactions/search")
                precondition(request.url!.host == (network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org"))
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                precondition(query.contains(URLQueryItem(name: "fields", value: "transaction_id,subnetwork_id")))
                precondition(query.contains(URLQueryItem(name: "resolve_previous_outpoints", value: "no")))
            }
            // Missing metadata is not treated as proof of a reward.
            let missing = WalletStore(profile, storage: storage)
            precondition(missing.mergeSyncedTransactions([normal], profileID: profile.id))
            IdentityHTTP.setup([:])
            let unknown = WalletSyncService(profile: profile, client: client, checkpoints: TransactionHistoryCheckpointStore(storage: storage))
            unknown.scheduleCoinbaseClassification(profile: profile, walletStore: missing)
            try await wait { unknown.coinbaseClassificationRun == nil }
            precondition(!missing.transactions[0].isCoinbase && missing.transactions[0].isVisibleInTransactionHistory(currentBlueScore: nil))
            // Late metadata cannot reclassify an account after switching away.
            IdentityHTTP.setup([normal.transactionID: IndexedTransaction.coinbaseSubnetworkID], mode: "delayed")
            let late = WalletSyncService(profile: profile, client: client, checkpoints: TransactionHistoryCheckpointStore(storage: storage))
            late.scheduleCoinbaseClassification(profile: profile, walletStore: missing)
            try await wait { !IdentityHTTP.requests.isEmpty }
            missing.selectedProfileID = UUID()
            try await wait { late.coinbaseClassificationRun == nil }
            precondition(!missing.transactions[0].isCoinbase)
            print("PASS \(network.rawValue): confirmed owned rewards only, ordinary pending/receive preservation, wallet-share amounts, bounded legacy backfill, persistence, no repeated requests and stale-account safety")
        }
        session.invalidateAndCancel()
    }
}
