import Foundation

private final class AdaptiveHTTP: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var calls: [URLRequest] = []
    static var status = 503
    static var delay: Double = 0
    static func setup(status: Int = 503, delay: Double = 0) {
        lock.lock(); defer { lock.unlock() }; self.status = status; self.delay = delay; calls = []
    }
    static var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.calls.append(request); let status = Self.status, delay = Self.delay; Self.lock.unlock()
        let address = (request.url!.host == "api.kaspa.org" ? "kaspa:" : "kaspatest:") + "qqqqqqqqq"
        let row: [String: Any] = ["transaction_id": request.url!.lastPathComponent,
            "is_accepted": true, "accepting_block_blue_score": 100, "block_time": 1_600_000_000_000,
            "subnetwork_id": IndexedTransaction.coinbaseSubnetworkID,
            "outputs": [["amount": 1000, "script_public_key_address": address]]]
        let bytes = try! JSONSerialization.data(withJSONObject: row)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct AdaptiveConfirmationChecks {
    static func id(_ value: Int) -> String { String(format: "%064x", value) }
    static func row(_ id: Int, profile: WalletProfile, date: Date, local: Bool = false,
                    coinbase: Bool = false, verified: TransactionAcceptanceVerification? = nil) -> WalletTransaction {
        WalletTransaction(profileID: profile.id, transactionID: self.id(id), destination: "Fixture",
            amountSompi: 1000, feeSompi: 0, broadcastAt: date, direction: local ? .sent : .received,
            status: .checking, isLocallyBroadcast: local, acceptanceVerification: verified, isCoinbase: coinbase)
    }
    @MainActor static func wait(_ condition: () throws -> Bool) async throws {
        for _ in 0..<400 { if try condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Adaptive confirmation check did not complete")
    }
    @MainActor static func main() async throws {
        let base = Date(timeIntervalSince1970: 1_900_000_000)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AdaptiveHTTP.self]
        let client = TransactionHistoryClient(session: URLSession(configuration: configuration), pause: { _ in })
        for network in KaspaNetwork.allCases {
            let profile = WalletProfile(name: "Adaptive", kpub: "fixture", network: network.rawValue,
                receiveAddresses: [network.addressPrefix + "qqqqqqqqq"])
            let old = (1...20).map { row($0, profile: profile, date: base.addingTimeInterval(-86400), coinbase: true) }
            let fresh = (101...110).map { row($0, profile: profile, date: base, local: true) }
            var schedule = ConfirmationReconciliationSchedule()
            let batch = schedule.dueTransactions(old + fresh, profile: profile, now: base)
            precondition(batch.count == 8 && batch.filter(\.isLocallyBroadcast).count == 4)
            precondition(batch.filter(\.isCoinbase).count == 4, "Older repairs were starved by new sends")
            for item in batch { schedule.recordAttempt(item, profile: profile, now: base) }
            let next = schedule.dueTransactions(old + fresh, profile: profile, now: base.addingTimeInterval(1))
            precondition(Set(next.map(\.transactionID)).isDisjoint(with: batch.map(\.transactionID)))
            let single = [fresh[0]]
            var quick = ConfirmationReconciliationSchedule()
            quick.recordAttempt(single[0], profile: profile, now: base)
            precondition(quick.dueTransactions(single, profile: profile, now: base.addingTimeInterval(2)).isEmpty)
            precondition(quick.dueTransactions(single, profile: profile, now: base.addingTimeInterval(3)).count == 1)
            quick.recordAttempt(single[0], profile: profile, now: base.addingTimeInterval(3))
            precondition(quick.dueTransactions(single, profile: profile, now: base.addingTimeInterval(8)).isEmpty)
            precondition(quick.dueTransactions(single, profile: profile, now: base.addingTimeInterval(9)).count == 1)
            precondition(quick.dueTransactions(single, profile: profile, now: base, force: true).count == 1)
            // New acceptance evidence bypasses the cooldown; unrelated records cannot.
            let changed = single[0].verifyingAcceptance(true, at: base.addingTimeInterval(4))
            precondition(quick.dueTransactions([changed], profile: profile, now: base.addingTimeInterval(4)).count == 1)
            let negative = row(200, profile: profile, date: base.addingTimeInterval(-86400), coinbase: true,
                verified: TransactionAcceptanceVerification(accepted: false, checkedAt: base))
            var negativeSchedule = ConfirmationReconciliationSchedule()
            precondition(negativeSchedule.dueTransactions([negative], profile: profile, now: base.addingTimeInterval(299)).isEmpty)
            precondition(negativeSchedule.dueTransactions([negative], profile: profile, now: base.addingTimeInterval(300)).count == 1)
            precondition(negativeSchedule.dueTransactions([negative], profile: profile, now: base, force: true).count == 1)
            var backoff = ConfirmationReconciliationSchedule()
            var clock = base
            for delay in [30.0, 60, 120, 240, 300, 300] {
                backoff.recordAttempt(old[0], profile: profile, now: clock)
                precondition(backoff.dueTransactions([old[0]], profile: profile, now: clock.addingTimeInterval(delay - 1)).isEmpty)
                clock = clock.addingTimeInterval(delay)
                precondition(backoff.dueTransactions([old[0]], profile: profile, now: clock).count == 1)
            }
            let alternateNetwork = KaspaNetwork.allCases.first { $0 != network }!
            let alternate = WalletProfile(id: profile.id, name: "Other network", kpub: profile.kpub,
                                          network: alternateNetwork.rawValue)
            precondition(backoff.dueTransactions([old[0]], profile: alternate, now: base).count == 1,
                         "A network inherited another network's cooldown")

            let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
                .appending(path: "AdaptiveChecks-" + UUID().uuidString))
            let wallet = WalletStore(profile, storage: storage)
            precondition(wallet.mergeSyncedTransactions(Array(old.prefix(2)), profileID: profile.id))
            let checkpoints = TransactionHistoryCheckpointStore(storage: storage)
            let service = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints)
            var now = base
            service.confirmationNow = { now }
            AdaptiveHTTP.setup()
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet)
            precondition(AdaptiveHTTP.requests.count == 2, "Each failed lookup multiplied into internal retries")
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet)
            precondition(AdaptiveHTTP.requests.count == 2)
            now = base.addingTimeInterval(30)
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet)
            precondition(AdaptiveHTTP.requests.count == 4)
            service.setHistoryRuntimeActive(false)
            await service.reconcilePendingTransactions(profile: profile, walletStore: wallet, force: true)
            precondition(AdaptiveHTTP.requests.count == 4, "Backgrounded acceptance checks kept running")
            service.setHistoryRuntimeActive(true)
            precondition(service.confirmationMaintenanceDelay(profile: profile, walletStore: wallet) == 15)
            precondition(wallet.mergeSyncedTransactions([fresh[0]], profileID: profile.id))
            precondition(service.confirmationMaintenanceDelay(profile: profile, walletStore: wallet) == 3)

            // Both entry orders share a single in-flight transaction lookup.
            for targetedFirst in [true, false] {
                let shared = WalletStore(profile, storage: storage)
                precondition(shared.mergeSyncedTransactions([old[0]], profileID: profile.id))
                let isolatedStorage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
                    .appending(path: "SharedLookup-" + UUID().uuidString))
                let queues = TargetedReconciliationStore(storage: isolatedStorage)
                let coordinated = WalletSyncService(profile: profile, client: client, checkpoints: checkpoints, targeted: queues)
                AdaptiveHTTP.setup(status: 200, delay: 0.1)
                if targetedFirst {
                    await coordinated.reconcileTransactionIDs([old[0].transactionID], profile: profile, walletStore: shared)
                    try await wait { AdaptiveHTTP.requests.count == 1 }
                    await coordinated.reconcilePendingTransactions(profile: profile, walletStore: shared)
                } else {
                    let pending = Task { await coordinated.reconcilePendingTransactions(profile: profile, walletStore: shared) }
                    try await wait { AdaptiveHTTP.requests.count == 1 }
                    await coordinated.reconcileTransactionIDs([old[0].transactionID], profile: profile, walletStore: shared)
                    await pending.value
                }
                try await wait { try queues.load(profile: profile).incoming.isEmpty }
                coordinated.setHistoryRuntimeActive(false)
                precondition(AdaptiveHTTP.requests.count == 1, "Targeted/confirmation workers duplicated the same request")
                precondition(shared.transactions[0].acceptingBlockBlueScore == 100)
            }
            print("PASS \(network.rawValue): recent-send priority, fair eight-row budget, 3–15s new-activity cadence, 30–300s unresolved backoff, five-minute negative-reward checks, changed-evidence reset, explicit retry, network isolation, bounded HTTP retries, background pause and shared targeted/confirmation lookup")
        }
    }
}
