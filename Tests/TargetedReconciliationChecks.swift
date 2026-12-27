import Foundation

private final class TargetedHTTP: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var handler: (URLRequest) -> (Int, Any, [String: String], Double) = { _ in (503, [:], [:], 0) }
    static var calls: [URLRequest] = []
    static func setup(_ handler: @escaping (URLRequest) -> (Int, Any, [String: String], Double)) {
        lock.lock(); defer { lock.unlock() }; self.handler = handler; calls = []
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.calls.append(request); let handler = Self.handler; Self.lock.unlock()
        let (status, object, headers, delay) = handler(request)
        let bytes = try! JSONSerialization.data(withJSONObject: object)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: nil, headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct TargetedReconciliationChecks {
    static func check(_ condition: @autoclosure () throws -> Bool, _ message: String = "Check failed") rethrows {
        let passed = try condition()
        precondition(passed, message)
    }
    static func txID(_ value: Int) -> String { String(format: "%064x", value) }
    static func reward(_ id: String, _ address: String) -> [String: Any] {
        ["transaction_id": id, "block_time": 1000, "is_accepted": true,
         "accepting_block_blue_score": 100, "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID,
         "outputs": [["amount": 5000, "script_public_key_address": address]]]
    }
    static func spend(_ id: String, _ point: String, _ address: String, time: Int64) -> [String: Any] {
        let parts = point.split(separator: ":")
        return ["transaction_id": id, "block_time": time, "is_accepted": true,
                "accepting_block_blue_score": 100,
                "inputs": [["previous_outpoint_hash": String(parts[0]), "previous_outpoint_index": String(parts[1]),
                            "previous_outpoint_address": address, "previous_outpoint_amount": 6000]],
                "outputs": [["amount": 5000, "script_public_key_address": address]]]
    }
    @MainActor static func wait(_ condition: () throws -> Bool) async throws {
        for _ in 0..<1500 {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Targeted repair did not reach its expected checkpoint")
    }
    @MainActor static func main() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TargetedHTTP.self]
        let client = TransactionHistoryClient(session: URLSession(configuration: configuration), pause: { _ in })
        let suite = "TargetedChecks-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        for network in KaspaNetwork.allCases {
            let root = FileManager.default.temporaryDirectory.appending(path: "Targeted-" + UUID().uuidString)
            let storage = ProtectedWalletStorage(directoryURL: root)
            let address = network.addressPrefix + String(repeating: "q", count: 62)
            let profile = WalletProfile(name: "Targeted", kpub: "public-fixture", network: network.rawValue,
                                        receiveAddresses: [address])
            let queues = TargetedReconciliationStore(storage: storage, defaults: defaults)
            // Wallet and network filenames cannot consume another account's queue.
            let other = WalletProfile(name: "Other", kpub: "other-fixture", network: network.rawValue, receiveAddresses: [address])
            try queues.enqueue(ids: [txID(999)], profile: other)
            try check(try queues.load(profile: profile).incoming.isEmpty)
            try check(try queues.load(profile: other).incoming.count == 1)
            // Persist first without hints; enrich just that job once its owner is resolved.
            let hintPoint = txID(998) + ":0"
            try queues.enqueue(outpoints: [hintPoint], profile: other)
            try check(try queues.load(profile: other).outgoing[0].addresses.isEmpty)
            try queues.enqueue(outpoints: [hintPoint], addresses: [address], profile: other)
            let extraAddress = network.addressPrefix + String(repeating: "p", count: 62)
            try queues.enqueue(ids: [txID(997)], profile: other)
            try queues.enqueue(addresses: [address, extraAddress], profile: other)
            try check(try queues.load(profile: other).outgoing[0].addresses == [address], "Known spender hints expanded during an unrelated flush")
            let wallet = WalletStore(profile, storage: storage)
            let checkpoints = TransactionHistoryCheckpointStore(storage: storage)
            let service = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: queues)
            let ids = (1...23).map(txID)
            try queues.enqueue(ids: ids + ids, profile: profile)
            let restored = TargetedReconciliationStore(storage: storage, defaults: defaults)
            try check(try restored.load(profile: profile).incoming.count == 23, "IDs above 16 were lost")
            TargetedHTTP.setup { request in
                (200, reward(request.url!.lastPathComponent, address), [:], 0.02)
            }
            service.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            // Arrive while the first network lookup is awaiting; acknowledgment must retain it.
            try await Task.sleep(for: .milliseconds(5))
            try queues.enqueue(ids: [txID(24)], profile: profile)
            try await wait { wallet.transactions.count == 4 }
            service.setHistoryRuntimeActive(false)
            let paused = TargetedHTTP.requests.count
            try await Task.sleep(for: .milliseconds(100))
            precondition(TargetedHTTP.requests.count == paused)
            try check(try queues.load(profile: profile).incoming.count == 20)
            let restarted = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: restored)
            restarted.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            try await wait { try restored.load(profile: profile).incoming.isEmpty }
            restarted.setHistoryRuntimeActive(false)
            precondition(wallet.transactions.count == 24)
            precondition(TargetedHTTP.requests.allSatisfy {
                $0.url!.host == (network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org")
            })

            // Work covered by a durable history pass does not issue duplicate requests.
            try queues.enqueue(ids: ids, profile: profile)
            TargetedHTTP.setup { _ in (503, [:], [:], 0) }
            let covered = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: queues)
            covered.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            try await wait { try queues.load(profile: profile).incoming.isEmpty }
            covered.setHistoryRuntimeActive(false)
            precondition(TargetedHTTP.requests.isEmpty)
            var initial = other
            initial.requiresInitialHistorySync = true
            let importing = WalletSyncService(profile: initial, client: client, checkpoints: checkpoints, targeted: queues)
            importing.resumeTargetedReconciliation(profile: initial, walletStore: WalletStore(initial, storage: storage))
            try await Task.sleep(for: .milliseconds(50))
            precondition(TargetedHTTP.requests.isEmpty, "Repair competed with initial discovery/history")
            importing.setHistoryRuntimeActive(false)
            let alternateNetwork = KaspaNetwork.allCases.first { $0 != network }!
            let alternate = WalletProfile(id: profile.id, name: "Other network", kpub: profile.kpub,
                network: alternateNetwork.rawValue, receiveAddresses: [])
            try check(try queues.load(profile: alternate).incoming.isEmpty)

            // A partial outgoing page removes only the proven spent outpoint and saves its cursor.
            let first = txID(101) + ":0", second = txID(102) + ":1"
            try queues.enqueue(outpoints: [first, second], addresses: [address], profile: profile)
            TargetedHTTP.setup { request in
                let before = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                    .first { $0.name == "before" }?.value
                if before == nil {
                    // The spender is after the first 25 rows, so a latest-25 lookup would miss it.
                    var rows = (0..<30).map { reward(txID(1000 + $0), address) }
                    for index in rows.indices { rows[index]["block_time"] = 2000 }
                    rows.append(spend(txID(201), first, address, time: 1500))
                    return (200, rows, ["X-Next-Page-Before": "1500"], 0)
                }
                return (200, [spend(txID(202), second, address, time: 1400)], [:], 0)
            }
            service.setHistoryRuntimeActive(true)
            service.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            try await wait { try queues.load(profile: profile).outgoing.first?.before == "1500" }
            service.setHistoryRuntimeActive(false)
            let remaining = try queues.load(profile: profile).outgoing
            precondition(remaining.count == 1 && remaining[0].outpoints == [second])
            let resumed = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: restored)
            resumed.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            try await wait { try queues.load(profile: profile).outgoing.isEmpty }
            resumed.setHistoryRuntimeActive(false)
            precondition(TargetedHTTP.requests.count == 2)
            precondition(wallet.transactions.contains { $0.transactionID == txID(201) })
            precondition(wallet.transactions.contains { $0.transactionID == txID(202) })

            // Failed/incomplete pages and false acceptance cannot clear unresolved outpoints.
            for mode in ["invalid-cursor", "incomplete", "not-accepted", "503"] {
                try queues.enqueue(outpoints: [first], addresses: [address], profile: profile)
                var queue = try queues.load(profile: profile)
                queue.outgoing[0].retryAt = .distantPast
                queue.outgoing[0].before = "1500"
                try queues.save(queue, profile: profile)
                TargetedHTTP.setup { _ in
                    var row = spend(txID(203), first, address, time: 1400)
                    if mode == "not-accepted" { row["is_accepted"] = false }
                    if mode == "incomplete" { row["inputs"] = [["previous_outpoint_hash": txID(101)]] }
                    return (mode == "503" ? 503 : 200, [row],
                            mode == "invalid-cursor" ? ["X-Next-Page-Before": "1600"] : [:], 0)
                }
                let repair = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: queues)
                repair.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
                try await wait { try queues.load(profile: profile).outgoing[0].retryAt > Date() }
                repair.setHistoryRuntimeActive(false)
                let saved = try queues.load(profile: profile).outgoing[0]
                precondition(saved.outpoints == [first])
                if mode != "not-accepted" { precondition(saved.before == "1500") }
                precondition(TargetedHTTP.requests.count == 1, "Targeted request multiplied into internal retries")
            }

            // A switched-away generation cannot publish or acknowledge a late response.
            try queues.enqueue(ids: [txID(301)], profile: profile)
            TargetedHTTP.setup { request in (200, reward(request.url!.lastPathComponent, address), [:], 0.15) }
            let stale = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: queues)
            stale.resumeTargetedReconciliation(profile: profile, walletStore: wallet)
            try await wait { !TargetedHTTP.requests.isEmpty }
            stale.activeProfileGeneration += 1
            try await Task.sleep(for: .milliseconds(250))
            stale.setHistoryRuntimeActive(false)
            precondition(!wallet.transactions.contains { $0.transactionID == txID(301) })
            try check(try queues.load(profile: profile).incoming.contains { $0.id == txID(301) })

            // Read errors/corruption must never become an empty, writable replacement.
            let filename = TargetedReconciliationStore.fileName(profile: profile)
            let savedBytes = try Data(contentsOf: root.appending(path: filename))
            let locked = ProtectedWalletStorage(directoryURL: root, readData: { _ in throw CocoaError(.fileReadNoPermission) })
            do {
                try TargetedReconciliationStore(storage: locked, defaults: defaults).enqueue(ids: [txID(302)], profile: profile)
                preconditionFailure("Unreadable protected queue was replaced")
            } catch {}
            try check(try Data(contentsOf: root.appending(path: filename)) == savedBytes)
            try Data("invalid".utf8).write(to: root.appending(path: filename))
            do { try queues.enqueue(ids: [txID(302)], profile: profile); preconditionFailure("Corrupt queue was replaced") } catch {}
            try check(try Data(contentsOf: root.appending(path: filename)) == Data("invalid".utf8))

            // Migration retains the old file/defaults as backups and imports once.
            let legacyProfile = WalletProfile(name: "Legacy", kpub: "legacy-fixture", network: network.rawValue, receiveAddresses: [address])
            let oldFile = "outgoing-reconciliation-\(legacyProfile.id.uuidString.lowercased()).json"
            let oldKey = "kassigner.outgoingReconciliation.v1." + legacyProfile.id.uuidString
            let legacy = try JSONSerialization.data(withJSONObject: ["outpointIDs": [first], "addresses": [address]])
            try legacy.write(to: root.appending(path: oldFile))
            defaults.set(legacy, forKey: oldKey)
            var migrated = try queues.load(profile: legacyProfile)
            precondition(migrated.outgoing.count == 1 && migrated.outgoing[0].outpoints == [first])
            migrated.outgoing = []; try queues.save(migrated, profile: legacyProfile)
            try check(try queues.load(profile: legacyProfile).outgoing.isEmpty)
            precondition(defaults.data(forKey: oldKey) == legacy)
            try check(try Data(contentsOf: root.appending(path: oldFile)) == legacy)

            // History persistence failure leaves the saved work available for retry.
            let failedProfile = WalletProfile(name: "Save failure", kpub: "failure-fixture", network: network.rawValue, receiveAddresses: [address])
            let badRoot = FileManager.default.temporaryDirectory.appending(path: "FailedRepair-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: badRoot.appending(path: "worker-history.json"), withIntermediateDirectories: true)
            let badStorage = ProtectedWalletStorage(directoryURL: badRoot)
            let badQueues = TargetedReconciliationStore(storage: badStorage, defaults: defaults)
            let badWallet = WalletStore(failedProfile, storage: badStorage)
            TargetedHTTP.setup { request in (200, reward(request.url!.lastPathComponent, address), [:], 0) }
            let failure = WalletSyncService(profile: failedProfile, client: client,
                checkpoints: TransactionHistoryCheckpointStore(storage: badStorage), targeted: badQueues)
            await failure.reconcileTransactionIDs([txID(401)], profile: failedProfile, walletStore: badWallet)
            try await wait { try badQueues.load(profile: failedProfile).incoming.first!.retryAt > Date() }
            failure.setHistoryRuntimeActive(false)
            try check(try badQueues.load(profile: failedProfile).incoming.count == 1)
            TargetedHTTP.setup { _ in (200, [spend(txID(402), first, address, time: 1400)], [:], 0) }
            failure.setHistoryRuntimeActive(true)
            await failure.reconcileRecentOutgoingTransactions(removedOutpointIDs: [first], addresses: [address],
                profile: failedProfile, walletStore: badWallet)
            try await wait { failure.targetedReconciliationError != nil }
            failure.setHistoryRuntimeActive(false)
            try check(try badQueues.load(profile: failedProfile).outgoing[0].outpoints == [first])
            try check(try badQueues.load(profile: failedProfile).outgoing[0].before == nil)
            print("PASS \(network.rawValue): durable >16 incoming work, restart/background resume, concurrent arrivals, exact partial outgoing acknowledgment, saved pagination, malformed/unaccepted/network failures, stale generations, protected storage failures and preserved legacy backups")
        }
    }
}
