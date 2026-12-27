import Foundation

private final class HistoryPageFixture: URLProtocol, @unchecked Sendable {
    typealias Reply = (Int, [[String: Any]], [String: String])
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> Reply)?
    private static var recorded: [URLRequest] = []
    static func install(_ value: @escaping (URLRequest) throws -> Reply) {
        lock.lock(); defer { lock.unlock() }; handler = value; recorded = []
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return recorded }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler; Self.recorded.append(request); Self.lock.unlock()
        do {
            let (status, rows, headers) = try handler!(request)
            let data = try JSONSerialization.data(withJSONObject: rows)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func before(_ request: URLRequest) -> String? {
        URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "before" }?.value
    }
}

@main struct IncrementalHistoryChecks {
    static func row(_ id: String, _ time: Int64, receive: String, change: String,
                    outgoing: Bool = false) -> [String: Any] {
        ["transaction_id": id, "block_time": time, "is_accepted": true,
         "accepting_block_time": time, "accepting_block_blue_score": 100,
         "inputs": [["previous_outpoint_hash": "source", "previous_outpoint_index": 0,
                     "previous_outpoint_address": outgoing ? receive : "external",
                     "previous_outpoint_amount": 1000]],
         "outputs": outgoing
            ? [["amount": 600, "script_public_key_address": "external"],
               ["amount": 390, "script_public_key_address": change]]
            : [["amount": 1000, "script_public_key_address": receive]]]
    }
    @MainActor static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HistoryPageFixture.self]
        let session = URLSession(configuration: configuration)
        let client = TransactionHistoryClient(session: session, pause: { _ in })
        let root = FileManager.default.temporaryDirectory.appending(path: "IncrementalHistory-" + UUID().uuidString)
        let storage = ProtectedWalletStorage(directoryURL: root)
        let store = TransactionHistoryCheckpointStore(storage: storage)
        var savedRows: [UUID: [String: WalletTransaction]] = [:]
        func persist(_ history: TransactionHistorySyncResult, _ profile: WalletProfile) -> Bool {
            var rows = savedRows[profile.id] ?? [:]
            for row in history.transactions { rows[row.transactionID] = row }
            do {
                try storage.saveVerified(Array(rows.values), fileName: "test-history-" + profile.id.uuidString + ".json")
                savedRows[profile.id] = rows
                return true
            } catch { return false }
        }
        for network in KaspaNetwork.allCases {
            let receive = network.addressPrefix + String(repeating: "q", count: 61) + "a"
            let change = network.addressPrefix + String(repeating: "q", count: 61) + "c"
            var profile = WalletProfile(name: "Incremental", kpub: "public-fixture", network: network.rawValue,
                receiveAddresses: [receive], changeAddresses: [change])
            let host = network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org"
            let incoming = row("incoming", 30_000, receive: receive, change: change)
            let outgoing = row("outgoing", 20_000, receive: receive, change: change, outgoing: true)
            let oldest = row("oldest", 10_000, receive: receive, change: change)
            HistoryPageFixture.install { request in
                precondition(request.url!.host == host)
                precondition(request.url!.path.hasSuffix("full-transactions-page"), "Reader must not depend on /active")
                if request.url!.path.contains(change) { return (200, [outgoing], [:]) }
                if HistoryPageFixture.before(request) == nil { return (200, [incoming, outgoing], ["X-Next-Page-Before": "20000"]) }
                precondition(HistoryPageFixture.before(request) == "20000")
                return (200, [oldest], [:])
            }
            let initial = try store.load(profile: profile)
            let first = try await client.incrementalTransactions(for: profile, checkpoint: initial,
                pageBudget: 1, pagesPerAddress: 1, overlapMilliseconds: 1000)
            precondition(first.hasMore && first.pagesRead == 1 && first.addressErrors.isEmpty)
            precondition(first.checkpoint.addresses[receive]?.coveredThrough == nil)
            precondition(first.checkpoint.addresses[receive]?.continuation?.before == "20000")
            // A failed row save must leave the disk checkpoint untouched.
            do {
                try store.commit(first, profile: profile, isCurrent: { true }, persistHistory: { _ in false })
                preconditionFailure("Progress advanced despite failed history persistence")
            } catch TransactionHistoryCheckpointError.historyNotSaved {}
            let stillInitial = try store.load(profile: profile)
            precondition(stillInitial.revision == nil && stillInitial.addresses.isEmpty)
            try store.commit(first, profile: profile, isCurrent: { true }, persistHistory: { persist($0, profile) })
            let reopenedStore = TransactionHistoryCheckpointStore(storage: storage)
            let resumedState = try reopenedStore.load(profile: profile)
            precondition(resumedState.addresses[receive]?.continuation?.before == "20000")
            let second = try await client.incrementalTransactions(for: profile, checkpoint: resumedState,
                pageBudget: 1, pagesPerAddress: 1, overlapMilliseconds: 1000)
            precondition(second.checkpoint.addresses[change]?.completedCycle == second.checkpoint.cycle)
            try store.commit(second, profile: profile, isCurrent: { true }, persistHistory: { persist($0, profile) })
            let third = try await client.incrementalTransactions(for: profile, checkpoint: store.load(profile: profile),
                pageBudget: 1, pagesPerAddress: 1, overlapMilliseconds: 1000)
            precondition(!third.hasMore && third.addressErrors.isEmpty)
            try store.commit(third, profile: profile, isCurrent: { true }, persistHistory: { persist($0, profile) })
            precondition(savedRows[profile.id]?.count == 3)
            precondition(savedRows[profile.id]?["outgoing"]?.direction == .sent)
            precondition(savedRows[profile.id]?["incoming"]?.direction == .received)
            let baseline = try store.load(profile: profile)
            precondition(baseline.addresses[receive]?.coveredThrough == 30_000)

            // A delayed record below an already-known transaction must still be fetched.
            let newer = row("newer", 40_000, receive: receive, change: change)
            let delayed = row("delayed", 29_500, receive: receive, change: change)
            HistoryPageFixture.install { request in
                if request.url!.path.contains(change) { return (200, [outgoing], [:]) }
                if HistoryPageFixture.before(request) == nil {
                    return (200, [newer, incoming, delayed], ["X-Next-Page-Before": "29500", "X-Page-Count": "3"])
                }
                precondition(HistoryPageFixture.before(request) == "29500", "Reader fetched old pages below its overlap")
                return (200, [outgoing], ["X-Next-Page-Before": "20000"])
            }
            let incremental = try await client.incrementalTransactions(for: profile, checkpoint: baseline,
                pageBudget: 6, pagesPerAddress: 2, overlapMilliseconds: 1000)
            precondition(!incremental.hasMore && incremental.pagesRead == 3)
            precondition(incremental.history.transactions.contains { $0.transactionID == "delayed" })
            precondition(!incremental.history.transactions.contains { $0.transactionID == "oldest" })
            try store.commit(incremental, profile: profile, isCurrent: { true }, persistHistory: { persist($0, profile) })
            precondition(savedRows[profile.id]?.count == 5)
            // A stale concurrent read cannot overwrite newer progress or invoke another save.
            do {
                try store.commit(incremental, profile: profile, isCurrent: { true }, persistHistory: { _ in
                    preconditionFailure("Stale checkpoint invoked history persistence")
                })
                preconditionFailure("Stale checkpoint overwrote newer progress")
            } catch TransactionHistoryCheckpointError.conflictingWrite {}
            let committed = try store.load(profile: profile)
            do {
                try store.commit(incremental, profile: profile, isCurrent: { false }, persistHistory: { _ in
                    preconditionFailure("Obsolete wallet mutated history")
                })
                preconditionFailure("Obsolete wallet committed progress")
            } catch is CancellationError {}
            let afterCancellation = try store.load(profile: profile)
            precondition(afterCancellation == committed)

            let otherNetwork = WalletProfile(id: profile.id, name: profile.name, kpub: profile.kpub,
                network: network == .mainnet ? KaspaNetwork.testnet10.rawValue : KaspaNetwork.mainnet.rawValue)
            let isolated = try store.load(profile: otherNetwork)
            precondition(isolated.revision == nil && isolated.addresses.isEmpty)
            do {
                _ = try await client.incrementalTransactions(for: otherNetwork, checkpoint: committed)
                preconditionFailure("Checkpoint crossed networks")
            } catch TransactionHistoryCheckpointError.invalidCheckpoint {}
            let lockedStore = TransactionHistoryCheckpointStore(storage: ProtectedWalletStorage(directoryURL: root,
                readData: { _ in throw CocoaError(.fileReadNoPermission) }))
            do {
                _ = try lockedStore.load(profile: profile)
                preconditionFailure("Unreadable progress was replaced with an empty baseline")
            } catch {}
            let preserved = try store.load(profile: profile)
            precondition(preserved == committed)

            // An address first discovered later needs its own complete baseline.
            let added = network.addressPrefix + String(repeating: "q", count: 61) + "e"
            profile.receiveAddresses.append(added)
            HistoryPageFixture.install { request in
                precondition(request.url!.path.contains(added))
                return (200, [row("new-address-old-activity", 500, receive: added, change: change)], [:])
            }
            let expanded = try await client.incrementalTransactions(for: profile, checkpoint: committed,
                pageBudget: 6, overlapMilliseconds: 1000)
            precondition(expanded.pagesRead == 1 && !expanded.hasMore)
            precondition(expanded.history.transactions.contains { $0.transactionID == "new-address-old-activity" })

            // Healthy addresses can commit while another address's API is failing.
            let failureProfile = WalletProfile(name: "Failure", kpub: "failure", network: network.rawValue,
                receiveAddresses: [receive], changeAddresses: [change])
            HistoryPageFixture.install { request in
                if request.url!.path.contains(receive) { return (503, [], [:]) }
                return (200, [outgoing], [:])
            }
            let partial = try await client.incrementalTransactions(for: failureProfile,
                checkpoint: store.load(profile: failureProfile), pageBudget: 2)
            precondition(partial.hasMore && partial.pagesRead == 1 && partial.addressErrors[receive] != nil)
            precondition(partial.checkpoint.addresses[receive] == nil)
            try store.commit(partial, profile: failureProfile, isCurrent: { true }, persistHistory: { persist($0, failureProfile) })
            let failureCheckpoint = try store.load(profile: failureProfile)
            precondition(failureCheckpoint.addresses[change]?.completedCycle == failureCheckpoint.cycle)

            // A repeated/nonadvancing cursor cannot be treated as completed history.
            let cursorProfile = WalletProfile(name: "Cursor", kpub: "cursor", network: network.rawValue,
                receiveAddresses: [receive], changeAddresses: [])
            HistoryPageFixture.install { request in
                if HistoryPageFixture.before(request) == nil {
                    return (200, [incoming], ["X-Next-Page-Before": "30000"])
                }
                return (200, [outgoing], ["X-Next-Page-Before": "30000"])
            }
            let invalid = try await client.incrementalTransactions(for: cursorProfile,
                checkpoint: store.load(profile: cursorProfile), pageBudget: 2)
            precondition(invalid.hasMore && invalid.pagesRead == 1 && invalid.addressErrors[receive] != nil)
            precondition(invalid.checkpoint.addresses[receive]?.continuation?.before == "30000")
            precondition(invalid.checkpoint.addresses[receive]?.coveredThrough == nil)

            let malformedProfile = WalletProfile(name: "Malformed", kpub: "malformed", network: network.rawValue,
                receiveAddresses: [receive], changeAddresses: [])
            HistoryPageFixture.install { _ in (200, [incoming], ["X-Page-Count": "2"]) }
            let malformed = try await client.incrementalTransactions(for: malformedProfile,
                checkpoint: store.load(profile: malformedProfile))
            precondition(malformed.pagesRead == 0 && malformed.hasMore)
            precondition(malformed.history.transactions.isEmpty && malformed.checkpoint.addresses.isEmpty)
            var unresolved = incoming
            unresolved["inputs"] = [["previous_outpoint_hash": "source", "previous_outpoint_index": 0]]
            HistoryPageFixture.install { _ in (200, [unresolved], [:]) }
            let incomplete = try await client.incrementalTransactions(for: malformedProfile,
                checkpoint: store.load(profile: malformedProfile))
            precondition(incomplete.pagesRead == 0 && incomplete.hasMore && incomplete.history.transactions.isEmpty)

            // Fair rotation: a small total budget must eventually visit every address.
            let pool = (0..<7).map { network.addressPrefix + String(repeating: "q", count: 61) + String($0) }
            let fairProfile = WalletProfile(name: "Fair", kpub: "fair", network: network.rawValue,
                receiveAddresses: pool, changeAddresses: [])
            HistoryPageFixture.install { _ in (200, [], [:]) }
            for _ in 0..<4 {
                let read = try await client.incrementalTransactions(for: fairProfile,
                    checkpoint: store.load(profile: fairProfile), pageBudget: 2, pagesPerAddress: 1)
                precondition(read.pagesRead <= 2)
                try store.commit(read, profile: fairProfile, isCurrent: { true }, persistHistory: { persist($0, fairProfile) })
            }
            let fair = try store.load(profile: fairProfile)
            precondition(pool.allSatisfy { fair.addresses[$0]?.completedCycle == fair.cycle })
            precondition(HistoryPageFixture.requests.count == pool.count)
            // Mining rewards have no inputs. A history beyond the old 100-page
            // full-scan ceiling must resume, complete, and retain every reward.
            let mining = network.addressPrefix + String(repeating: "q", count: 61) + "r"
            let miningProfile = WalletProfile(name: "Mining", kpub: "mining", network: network.rawValue,
                receiveAddresses: [mining], changeAddresses: [])
            let day: Int64 = 86_400_000
            let tip: Int64 = 200_000_000_000
            func reward(_ index: Int, time: Int64? = nil) -> [String: Any] {
                var value: [String: Any] = [
                    "transaction_id": "reward-" + String(index), "block_time": time ?? tip - Int64(index) * day,
                    "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID,
                    "is_accepted": true, "accepting_block_blue_score": 100,
                    "outputs": [["amount": 50_000_000_000, "script_public_key_address": mining],
                                ["amount": 123, "script_public_key_address": "outside"]]]
                if index % 3 == 0 { value["inputs"] = NSNull() }
                if index % 3 == 1 { value["inputs"] = [Any]() }
                return value
            }
            HistoryPageFixture.install { request in
                let page = HistoryPageFixture.before(request).flatMap(Int64.init).map { Int((tip - $0) / day) + 1 } ?? 0
                precondition(page <= 104)
                return (200, [reward(page)], page == 104 ? [:] : ["X-Next-Page-Before": String(tip - Int64(page) * day)])
            }
            var miningComplete = false
            for _ in 0..<60 where !miningComplete {
                let read = try await client.incrementalTransactions(for: miningProfile,
                    checkpoint: store.load(profile: miningProfile))
                precondition(read.addressErrors.isEmpty && read.pagesRead <= 6)
                precondition(read.history.graphs.isEmpty, "Mining baseline eagerly cached every reward graph")
                precondition(read.history.transactions.allSatisfy {
                    $0.direction == .received && $0.kind == .received && $0.feeSompi == 0 && $0.amountSompi == 50_000_000_000
                })
                try store.commit(read, profile: miningProfile, isCurrent: { true }, persistHistory: { persist($0, miningProfile) })
                miningComplete = !read.hasMore
            }
            precondition(miningComplete && savedRows[miningProfile.id]?.count == 105)
            let decodedReward = try JSONDecoder().decode(IndexedTransaction.self,
                from: JSONSerialization.data(withJSONObject: reward(0)))
            let onDemandGraph = try client.makeTransactionGraph(decodedReward, fallbackID: "reward-0")
            precondition(onDemandGraph.inputs.isEmpty && onDemandGraph.outputs.count == 2)
            precondition(HistoryPageFixture.requests.count == 105)
            let rewardSpend = row("reward-spend", tip + 500, receive: mining, change: "outside", outgoing: true)
            HistoryPageFixture.install { request in
                guard let before = HistoryPageFixture.before(request) else {
                    return (200, [reward(999, time: tip + 1000), rewardSpend, reward(0)], ["X-Next-Page-Before": String(tip)])
                }
                let page = Int((tip - (Int64(before) ?? 0)) / day) + 1
                return (200, [reward(page)], ["X-Next-Page-Before": String(tip - Int64(page) * day)])
            }
            var caughtUp = false
            for _ in 0..<3 where !caughtUp {
                let read = try await client.incrementalTransactions(for: miningProfile,
                    checkpoint: store.load(profile: miningProfile))
                precondition(read.addressErrors.isEmpty)
                try store.commit(read, profile: miningProfile, isCurrent: { true }, persistHistory: { persist($0, miningProfile) })
                caughtUp = !read.hasMore
            }
            precondition(caughtUp && HistoryPageFixture.requests.count == 3)
            precondition(savedRows[miningProfile.id]?.count == 107)
            precondition(savedRows[miningProfile.id]?["reward-spend"]?.direction == .sent)

            print("PASS", network.rawValue, "bootstrap, saved restart/resume, overlap, new addresses, save-before-checkpoint, conflict/cancellation, partial failure, cursor validation, fair page budgets and 105-page coinbase mining history")
        }
        session.invalidateAndCancel()
    }
}
