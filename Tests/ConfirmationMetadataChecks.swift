import Foundation

private final class ConfirmationHTTP: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var transaction: [String: Any] = [:]
    private static var block: [String: Any] = [:]
    private static var blockStatus = 200
    private static var calls: [URLRequest] = []
    static func setup(transaction: [String: Any], block: [String: Any], status: Int = 200) {
        lock.lock(); defer { lock.unlock() }
        self.transaction = transaction; self.block = block; blockStatus = status; calls = []
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let isBlock = request.url!.path.hasPrefix("/blocks/")
        var object = isBlock ? Self.block : Self.transaction
        let status = isBlock ? Self.blockStatus : 200
        Self.calls.append(request)
        Self.lock.unlock()
        if !isBlock { object["transaction_id"] = request.url!.lastPathComponent }
        // Same hash deliberately has different scores across networks.
        if object["networkScores"] as? Bool == true {
            object.removeValue(forKey: "networkScores")
            object["header"] = ["blueScore": request.url!.host == "api.kaspa.org" ? "100" : "200"]
        }
        let output = try! JSONSerialization.data(withJSONObject: object)
        DispatchQueue.global().asyncAfter(deadline: .now() + (isBlock ? 0.02 : 0)) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: output)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct ConfirmationMetadataChecks {
    @MainActor static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConfirmationHTTP.self]
        let session = URLSession(configuration: configuration)
        func client() -> TransactionHistoryClient { TransactionHistoryClient(session: session, pause: { _ in }) }
        let hash = String(repeating: "a", count: 64)
        let id = String(repeating: "b", count: 64)
        for network in KaspaNetwork.allCases {
            let receive = network.addressPrefix + String(repeating: "q", count: 62)
            let profile = WalletProfile(name: "Mining", kpub: "public-fixture", network: network.rawValue, receiveAddresses: [receive])
            let base: [String: Any] = ["is_accepted": true, "accepting_block_hash": hash,
                "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID, "inputs": NSNull(),
                "block_time": 1_600_000_000_000, "outputs": [["amount": 12345, "script_public_key_address": receive]]]
            let good: [String: Any] = ["header": ["blueScore": "100", "daaScore": "999999"],
                "verboseData": ["hash": hash]]
            for numeric in [false, true] {
                var block = good
                if numeric { block["header"] = ["blueScore": 100, "daaScore": 999999] }
                ConfirmationHTTP.setup(transaction: base, block: block)
                let reader = client()
                let row = try await reader.transaction(id: id, for: profile, bypassCache: true)!
                precondition(row.acceptingBlockBlueScore == 100 && row.reportedAcceptance == true)
                precondition(!row.requiresAcceptanceResolution && row.confirmationPresentation(currentBlueScore: 102) == .count(2))
                precondition(row.confirmationPresentation(currentBlueScore: 350) == .confirmed)
                precondition(row.confirmationPresentation(currentBlueScore: nil) == .checking)
                precondition(row.amountSompi == 12345 && row.feeSompi == 0 && row.direction == .received)
                let blockRequests = ConfirmationHTTP.requests.filter { $0.url!.path.hasPrefix("/blocks/") }
                precondition(blockRequests.count == 1)
                let request = blockRequests[0]
                precondition(request.url!.host == (network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org"))
                precondition(request.url!.lastPathComponent == hash)
                precondition(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                    .contains(URLQueryItem(name: "includeTransactions", value: "false")))
                let again = try await reader.transaction(id: String(repeating: "c", count: 64), for: profile)!
                precondition(again.acceptingBlockBlueScore == 100)
                precondition(ConfirmationHTTP.requests.filter { $0.url!.path.hasPrefix("/blocks/") }.count == 1)
                let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
                    .appending(path: "RecoveredConfirmation-" + UUID().uuidString))
                try storage.saveVerified([row], fileName: "history.json")
                let restored = try storage.loadIfPresent([WalletTransaction].self, fileName: "history.json")!
                precondition(restored[0].acceptingBlockBlueScore == 100 && !restored[0].requiresAcceptanceResolution)
                let negative = row.verifyingAcceptance(false)
                precondition(row.preservingAcceptance(from: negative) == negative)
                let reaccepted = row.verifyingAcceptance(true, at: Date().addingTimeInterval(1)).preservingAcceptance(from: negative)
                precondition(reaccepted.confirmationPresentation(currentBlueScore: 350) == .confirmed)
            }
            // No acceptance flag/hash, rejection, or malformed hashes cannot manufacture evidence.
            for mode in ["rejected", "unknown", "missing-hash", "malformed-hash", "has-score"] {
                var transaction = base
                if mode == "rejected" { transaction["is_accepted"] = false }
                if mode == "unknown" { transaction.removeValue(forKey: "is_accepted") }
                if mode == "missing-hash" { transaction.removeValue(forKey: "accepting_block_hash"); transaction["block_hash"] = [hash] }
                if mode == "malformed-hash" { transaction["accepting_block_hash"] = "../blocks" }
                if mode == "has-score" { transaction["accepting_block_blue_score"] = 75 }
                ConfirmationHTTP.setup(transaction: transaction, block: good)
                let row = try await client().transaction(id: id, for: profile)!
                precondition(ConfirmationHTTP.requests.allSatisfy { !$0.url!.path.hasPrefix("/blocks/") })
                if mode == "has-score" { precondition(row.acceptingBlockBlueScore == 75) }
                else { precondition(row.acceptingBlockBlueScore == nil && row.confirmationPresentation(currentBlueScore: 999999) == .checking) }
            }
            // Missing/pruned, mismatched, and malformed block data remains unresolved.
            for mode in ["wrong-hash", "missing-score", "negative", "fractional", "overflow", "404", "503"] {
                var block = good
                if mode == "wrong-hash" { block["verboseData"] = ["hash": String(repeating: "d", count: 64)] }
                if mode == "missing-score" { block["header"] = ["daaScore": "100", "timestamp": "1"] }
                if mode == "negative" { block["header"] = ["blueScore": -1] }
                if mode == "fractional" { block["header"] = ["blueScore": "100.5"] }
                if mode == "overflow" { block["header"] = ["blueScore": "18446744073709551616"] }
                ConfirmationHTTP.setup(transaction: base, block: block, status: Int(mode) ?? 200)
                let reader = client()
                for _ in 0..<2 {
                    let row = try await reader.transaction(id: id, for: profile)!
                    precondition(row.acceptingBlockBlueScore == nil && row.requiresAcceptanceResolution)
                    precondition(row.confirmationPresentation(currentBlueScore: 999999) == .checking && row.amountSompi == 12345)
                }
                precondition(ConfirmationHTTP.requests.filter { $0.url!.path.hasPrefix("/blocks/") }.count == 1,
                    "Unavailable accepting metadata bypassed its retry cooldown")
            }
            // Concurrent transactions sharing an accepting block share the lookup.
            ConfirmationHTTP.setup(transaction: base, block: good)
            let shared = client()
            async let first = shared.transaction(id: id, for: profile)
            async let second = shared.transaction(id: String(repeating: "e", count: 64), for: profile)
            let rows = try await [first, second]
            precondition(rows.allSatisfy { $0?.acceptingBlockBlueScore == 100 })
            precondition(ConfirmationHTTP.requests.filter { $0.url!.path.hasPrefix("/blocks/") }.count == 1)
            print("PASS \(network.rawValue): accepting-header recovery, exact block identity, numeric/string scores, shared/cooldown cache, persistence and unchanged confirmation threshold; no DAA/time/containing-block guesses")
        }
        // Identical hashes must never share scores across Mainnet and Testnet 10.
        let shared = client()
        let base: [String: Any] = ["is_accepted": true, "accepting_block_hash": hash, "inputs": [],
            "outputs": [["amount": 1, "script_public_key_address": "kaspa:qqqqqqqqq"],
                        ["amount": 1, "script_public_key_address": "kaspatest:qqqqqqqqq"]]]
        ConfirmationHTTP.setup(transaction: base, block: ["networkScores": true, "verboseData": ["hash": hash]])
        for network in KaspaNetwork.allCases {
            let profile = WalletProfile(name: "Isolation", kpub: "fixture", network: network.rawValue,
                receiveAddresses: [network.addressPrefix + "qqqqqqqqq"])
            let row = try await shared.transaction(id: id, for: profile)!
            precondition(row.acceptingBlockBlueScore == (network == .mainnet ? 100 : 200))
        }
        precondition(ConfirmationHTTP.requests.filter { $0.url!.path.hasPrefix("/blocks/") }.count == 2)
        session.invalidateAndCancel()
        print("PASS cross-network accepting-block cache isolation")
    }
}
