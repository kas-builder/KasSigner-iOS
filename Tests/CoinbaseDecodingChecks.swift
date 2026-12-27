import Foundation

private final class CoinbaseHTTPFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var payload: [String: Any] = [:]
    static func set(_ value: [String: Any]) { lock.lock(); defer { lock.unlock() }; payload = value }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    private func body() -> Data {
        if let data = request.httpBody { return data }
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
        Self.lock.lock(); let value = Self.payload; Self.lock.unlock()
        let object: Any
        if request.url!.path == "/addresses/active" {
            let addresses = (try! JSONSerialization.jsonObject(with: body()) as! [String: [String]])["addresses"]!
            object = addresses.map { ["address": $0, "active": true] as [String: Any] }
        } else if request.url!.path.hasSuffix("full-transactions-page") { object = [value] }
        else { object = value }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200,
            httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@main struct CoinbaseDecodingChecks {
    static func decode(_ row: [String: Any]) throws -> IndexedTransaction {
        try JSONDecoder().decode(IndexedTransaction.self, from: JSONSerialization.data(withJSONObject: row))
    }
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CoinbaseHTTPFixture.self]
        let session = URLSession(configuration: config)
        let client = TransactionHistoryClient(session: session, pause: { _ in })
        for network in KaspaNetwork.allCases {
            let receive = network.addressPrefix + String(repeating: "q", count: 61) + "a"
            let change = network.addressPrefix + String(repeating: "q", count: 61) + "c"
            let outside = network.addressPrefix + String(repeating: "q", count: 61) + "e"
            let id = String(repeating: "a", count: 64)
            let profile = WalletProfile(name: "Coinbase", kpub: "public-fixture", network: network.rawValue,
                receiveAddresses: [receive], changeAddresses: [change])
            let base: [String: Any] = ["transaction_id": id, "block_time": 1_800_000_000_000,
                "is_accepted": true, "accepting_block_blue_score": 100,
                "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID,
                "outputs": [["amount": 1500, "script_public_key_address": receive],
                            ["amount": 500, "script_public_key_address": change],
                            ["amount": 99, "script_public_key_address": outside]]]
            for variant in 0..<3 {
                var reward = base
                if variant == 0 { reward["inputs"] = NSNull() }
                if variant == 1 { reward["inputs"] = [Any]() }
                // Variant 2 omits inputs, matching optional API fields.
                let indexed = try decode(reward)
                precondition(indexed.isCoinbase && indexed.inputs?.isEmpty == true)
                let graph = try client.makeTransactionGraph(indexed, fallbackID: id)
                precondition(graph.inputs.isEmpty && graph.outputs.count == 3 && graph.feeSompi == 0)
                precondition(graph.isCoinbase == true && graph.isCoinbaseReward && !graph.needsCoinbaseMetadata)
                if variant == 0 {
                    let encoded = try JSONEncoder().encode(graph)
                    let decodedGraph = try JSONDecoder().decode(TransactionGraphDetails.self, from: encoded)
                    precondition(decodedGraph == graph)
                    var legacyJSON = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
                    legacyJSON.removeValue(forKey: "isCoinbase")
                    let legacy = try JSONDecoder().decode(TransactionGraphDetails.self,
                        from: JSONSerialization.data(withJSONObject: legacyJSON))
                    precondition(legacy.isCoinbase == nil && !legacy.isCoinbaseReward && legacy.needsCoinbaseMetadata)
                    let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
                        .appending(path: "CoinbaseGraph-" + UUID().uuidString))
                    let cache = TransactionGraphCache(storage: storage)
                    await cache.save([legacy], profileID: profile.id, markRefreshed: true)
                    precondition(cache.shouldRefresh(legacy, profileID: profile.id), "Legacy reward metadata stayed cached as Inputs 0")
                    await cache.save([graph], profileID: profile.id)
                    precondition(!cache.shouldRefresh(graph, profileID: profile.id))
                    // A legacy or incomplete response must not erase the classification.
                    await cache.save([legacy], profileID: profile.id)
                    let reopened = await TransactionGraphCache(storage: storage).graph(profileID: profile.id, transactionID: id)
                    precondition(reopened == graph && reopened?.inputs.isEmpty == true)
                    var emptyNative = base
                    emptyNative["subnetwork_id"] = String(repeating: "00", count: 20)
                    emptyNative["inputs"] = [Any]()
                    let notReward = try client.makeTransactionGraph(decode(emptyNative), fallbackID: id)
                    precondition(notReward.isCoinbase == false && !notReward.isCoinbaseReward)
                }
                CoinbaseHTTPFixture.set(reward)
                let fetchedGraph = try await client.transactionGraph(id: id, for: profile)
                precondition(fetchedGraph == graph)
                let full = try await client.transactions(for: profile)
                let incremental = try await client.incrementalTransactions(for: profile,
                    checkpoint: TransactionHistoryCheckpoint(profile: profile))
                precondition(incremental.addressErrors.isEmpty && !incremental.hasMore)
                for history in [full, incremental.history] {
                    precondition(history.transactions.count == 1)
                    let row = history.transactions[0]
                    precondition(row.direction == .received && row.kind == .received)
                    precondition(row.amountSompi == 2000 && row.feeSompi == 0)
                }
                let single = try await client.transaction(id: id, for: profile)
                precondition(single?.amountSompi == 2000 && single?.direction == .received)
            }
            // Unknown/native/reversed/truncated IDs cannot turn missing normal inputs into rewards.
            for marker in [nil, String(repeating: "00", count: 20), "01",
                           String(repeating: "00", count: 19) + "01", "ff" + String(repeating: "00", count: 19)] as [String?] {
                for omit in [false, true] {
                    var incomplete = base
                    incomplete["subnetwork_id"] = marker
                    if !omit { incomplete["inputs"] = NSNull() }
                    let indexed = try decode(incomplete)
                    precondition(!indexed.isCoinbase && indexed.inputs == nil)
                    do { _ = try client.makeTransactionGraph(indexed, fallbackID: id); preconditionFailure("Incomplete normal graph accepted") } catch {}
                    CoinbaseHTTPFixture.set(incomplete)
                    do { _ = try await client.transactions(for: profile); preconditionFailure("Incomplete normal history accepted") } catch {}
                    let rejected = try await client.incrementalTransactions(for: profile,
                        checkpoint: TransactionHistoryCheckpoint(profile: profile))
                    precondition(rejected.pagesRead == 0 && rejected.hasMore && !rejected.addressErrors.isEmpty)
                    precondition(rejected.history.transactions.isEmpty && rejected.checkpoint.addresses.isEmpty)
                }
            }
            let normalInput: [String: Any] = ["previous_outpoint_hash": "source", "previous_outpoint_index": 0,
                "previous_outpoint_address": receive, "previous_outpoint_amount": 1000]
            for malformed: Any in [[normalInput], "not-an-input-array", 123] {
                var reward = base; reward["inputs"] = malformed
                do { _ = try decode(reward); preconditionFailure("Malformed coinbase input data was silently discarded") } catch {}
            }
            var absentOutputs = base; absentOutputs["inputs"] = NSNull(); absentOutputs["outputs"] = NSNull()
            let withoutOutputs = try decode(absentOutputs)
            precondition(withoutOutputs.inputs?.isEmpty == true && withoutOutputs.outputs == nil)
            do { _ = try client.makeTransactionGraph(withoutOutputs, fallbackID: id); preconditionFailure("Missing outputs were invented") } catch {}
            var unaccepted = base; unaccepted["inputs"] = NSNull(); unaccepted["is_accepted"] = false
            let unacceptedRows = client.mapTransactions([try decode(unaccepted)], profileID: profile.id,
                receiveAddresses: [receive], changeAddresses: [change])
            precondition(unacceptedRows.first?.status == .checking && unacceptedRows.first?.acceptingBlockBlueScore == nil)
            var ordinary = base
            ordinary["subnetwork_id"] = String(repeating: "00", count: 20)
            ordinary["inputs"] = [normalInput]
            ordinary["outputs"] = [["amount": 600, "script_public_key_address": outside],
                                   ["amount": 390, "script_public_key_address": change]]
            let normal = try decode(ordinary)
            let normalGraph = try client.makeTransactionGraph(normal, fallbackID: id)
            let mapped = client.mapTransactions([normal], profileID: profile.id, receiveAddresses: [receive], changeAddresses: [change])
            precondition(!normal.isCoinbase && normalGraph.inputs.count == 1 && normalGraph.feeSompi == 10)
            precondition(normalGraph.isCoinbase == false && !normalGraph.isCoinbaseReward)
            precondition(mapped.first?.direction == .sent && mapped.first?.amountSompi == 600 && mapped.first?.feeSompi == 10)
            print("PASS", network.rawValue, "coinbase history and graph classification, legacy-cache upgrade and persistence, zero real reward inputs, reward fees and unchanged ordinary sends")
        }
        session.invalidateAndCancel()
    }
}
