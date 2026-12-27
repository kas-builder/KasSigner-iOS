import Foundation

private final class AddressStatusFixture: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var active = Set<String>()
    private static var failing = false
    private static var partial = false
    private static var calls: [(String, [String])] = []
    private static var concurrent = 0
    private static var peak = 0
    static func configure(counts: [String: Int] = [:], active: Set<String> = [],
                          failing: Bool = false, partial: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        self.counts = counts; self.active = active; self.failing = failing; self.partial = partial
        calls = []; concurrent = 0; peak = 0
    }
    static var maximumConcurrent: Int { lock.lock(); defer { lock.unlock() }; return peak }
    static var requests: [(String, [String])] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let isBatch = request.httpMethod == "POST"
        let addresses: [String]
        if isBatch {
            let data: Data
            if let body = request.httpBody { data = body }
            else {
                let stream = request.httpBodyStream!; stream.open(); defer { stream.close() }
                var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }; bytes.append(buffer, count: count)
                }
                data = bytes
            }
            addresses = (try! JSONSerialization.jsonObject(with: data) as! [String: [String]])["addresses"]!
        } else { addresses = [url.pathComponents[url.pathComponents.count - 2]] }
        Self.lock.lock()
        let failure = Self.failing, partial = Self.partial
        let rows = addresses.map { ["address": $0, "active": Self.active.contains($0)] as [String: Any] }
        let count = Self.counts[addresses[0]] ?? 0
        Self.calls.append((isBatch ? "POST" : "GET", addresses))
        Self.concurrent += 1; Self.peak = max(Self.peak, Self.concurrent)
        Self.lock.unlock()
        let bytes = isBatch
            ? try! JSONSerialization.data(withJSONObject: partial ? [] : rows)
            : Data("{\"total\":\(count)}".utf8)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) { [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: failure ? 503 : 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            Self.lock.lock(); Self.concurrent -= 1; Self.lock.unlock()
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@MainActor private final class UsageClock { var date = Date(timeIntervalSince1970: 1_800_000_000) }

@main struct SharedAddressUsageChecks {
    @MainActor static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 { if predicate() { return }; try await Task.sleep(for: .milliseconds(5)) }
        preconditionFailure("Shared usage check timed out")
    }
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AddressStatusFixture.self]
        let session = URLSession(configuration: config)
        let root = FileManager.default.temporaryDirectory.appending(path: "SharedUsage-" + UUID().uuidString)
        let storage = ProtectedWalletStorage(directoryURL: root)
        let clock = UsageClock()
        let service = AddressUsageChecker(session: session, storage: storage, now: { clock.date })
        for prefix in ["kaspa:", "kaspatest:"] {
            let used = prefix + "verified-used", fresh = prefix + "fresh"
            AddressStatusFixture.configure(counts: [used: 5])
            let initial = try await service.status(for: used)
            precondition(initial == .used && AddressStatusFixture.requests.count == 1)
            AddressStatusFixture.configure() // Any further API result would incorrectly say Fresh.
            let forced = try await service.status(for: used, forceRefresh: true)
            let listed = try await service.statuses(for: [used])
            precondition(forced == .used && listed[used] == .used && AddressStatusFixture.requests.isEmpty)
            let reopened = AddressUsageChecker(session: session, storage: storage, now: { clock.date })
            precondition(reopened.cachedStatus(for: used) == .used)
            let afterRestart = try await reopened.status(for: used, forceRefresh: true)
            precondition(afterRestart == .used && AddressStatusFixture.requests.isEmpty)

            let firstFresh = try await service.status(for: fresh)
            clock.date += 29
            let cachedFresh = try await service.status(for: fresh)
            precondition(firstFresh == .fresh && cachedFresh == .fresh && AddressStatusFixture.requests.count == 1)
            clock.date += 2
            precondition(service.cachedStatus(for: fresh) == nil)
            _ = try await service.status(for: fresh)
            precondition(AddressStatusFixture.requests.count == 2)
            _ = try await service.status(for: fresh, forceRefresh: true)
            precondition(AddressStatusFixture.requests.count == 3)
            let restarted = AddressUsageChecker(session: session, storage: storage, now: { clock.date })
            precondition(restarted.cachedStatus(for: fresh) == nil)
            _ = try await restarted.status(for: fresh)
            precondition(AddressStatusFixture.requests.count == 4)

            let batchUsed = prefix + "batch-used", batchFresh = prefix + "batch-fresh"
            AddressStatusFixture.configure(active: [batchUsed])
            let batch = try await service.statuses(for: [used, batchUsed, batchFresh])
            precondition(batch[used] == .used && batch[batchUsed] == .used && batch[batchFresh] == .unavailable)
            precondition(AddressStatusFixture.requests.count == 1 && AddressStatusFixture.requests[0].0 == "POST")
            precondition(!AddressStatusFixture.requests[0].1.contains(used))
            _ = try await service.status(for: batchUsed, forceRefresh: true)
            precondition(service.cachedStatus(for: batchFresh) == nil)
            _ = try await service.status(for: batchFresh)
            precondition(AddressStatusFixture.requests.count == 2)
            clock.date += 31
            AddressStatusFixture.configure()
            _ = try await service.statuses(for: [used, batchUsed, batchFresh])
            precondition(AddressStatusFixture.requests.count == 1 && AddressStatusFixture.requests[0].1 == [batchFresh])
            let savedBatch = AddressUsageChecker(session: session, storage: storage, now: { clock.date })
            precondition(savedBatch.cachedStatus(for: batchUsed) == .used)

            let shared = prefix + "overlap", extra = prefix + "extra"
            AddressStatusFixture.configure(counts: [shared: 1])
            let one = Task { try await service.status(for: shared) }
            try await wait { AddressStatusFixture.requests.count == 1 }
            let two = Task { try await service.statuses(for: [shared, extra]) }
            let a = try await one.value, b = try await two.value
            precondition(a == .used && b[shared] == .used && b[extra] == .unavailable)
            precondition(AddressStatusFixture.requests.count == 2)
            precondition(AddressStatusFixture.requests.filter { $0.0 == "POST" }.allSatisfy { !$0.1.contains(shared) })
            let reverse = prefix + "batch-first"
            AddressStatusFixture.configure(active: [reverse])
            let list = Task { try await service.statuses(for: [reverse]) }
            try await wait { AddressStatusFixture.requests.count == 1 }
            let qr = Task { try await service.status(for: reverse, forceRefresh: true) }
            let listValue = try await list.value, qrValue = try await qr.value
            precondition(listValue[reverse] == .used && qrValue == .used && AddressStatusFixture.requests.count == 1)

            let unknown = prefix + "unavailable"
            AddressStatusFixture.configure(failing: true)
            do { _ = try await service.status(for: unknown); preconditionFailure("API failure became Fresh") } catch {}
            precondition(service.cachedStatus(for: unknown) == nil)
            AddressStatusFixture.configure()
            let retried = try await service.status(for: unknown)
            precondition(retried == .fresh && AddressStatusFixture.requests.count == 1)
            let incomplete = prefix + "partial"
            AddressStatusFixture.configure(partial: true)
            do { _ = try await service.statuses(for: [incomplete]); preconditionFailure("Partial response became Fresh") } catch {}
            precondition(service.cachedStatus(for: incomplete) == nil)
            AddressStatusFixture.configure()
            _ = try await service.statuses(for: [incomplete])
            precondition(AddressStatusFixture.requests.count == 1)

            let candidate = try await FreshReceiveAddressSelection.index(in: [used, batchUsed, fresh], cachedIndex: 0,
                isLocallyUsed: { _ in false }, verifyCandidate: { try await service.status(for: $0) == .fresh },
                fetchActive: { try await service.activeAddresses(in: $0) })
            precondition(candidate == 2, "Fresh selection returned a verified Used address")

            // Reproduce the user's report: batch says inactive for 2...6,
            // but count proves 2...5 used. Open Receive must go straight to 6.
            let sequence = (2...6).map { prefix + "selection-address-" + String($0) }
            let counts = Dictionary(uniqueKeysWithValues: sequence.dropLast().map { ($0, 1) })
            AddressStatusFixture.configure(counts: counts)
            let provisional = try await service.statuses(for: sequence)
            precondition(provisional.values.allSatisfy { $0 == .unavailable })
            precondition(sequence.allSatisfy { service.cachedStatus(for: $0) == nil })
            let chosen = try await FreshReceiveAddressSelection.index(in: sequence, cachedIndex: 0,
                isLocallyUsed: { _ in false },
                verifyCandidate: { try await service.status(for: $0, forceRefresh: true) == .fresh },
                fetchActive: { try await service.activeAddresses(in: $0) })
            precondition(chosen == 4, "Receive stopped at a batch-inactive but actually used address")
            precondition(sequence.dropLast().allSatisfy { service.cachedStatus(for: $0) == .used })
            precondition(AddressStatusFixture.requests.filter { $0.0 == "GET" }.count == 5)
            let manualCheck = try await service.status(for: sequence[4], forceRefresh: true)
            precondition(manualCheck == .fresh, "The chosen address changed to Used on manual verification")
            let resumed = try await FreshReceiveAddressSelection.index(in: sequence, cachedIndex: chosen,
                isLocallyUsed: { _ in false },
                verifyCandidate: { try await service.status(for: $0, forceRefresh: true) == .fresh },
                fetchActive: { _ in preconditionFailure("Verified cached candidate unnecessarily rescanned the pool") })
            precondition(resumed == 4)

            // A count check must not accept a concurrently running negative batch result.
            let disagreement = prefix + "batch-count-disagreement"
            AddressStatusFixture.configure(counts: [disagreement: 1])
            let negativeBatch = Task { try await service.statuses(for: [disagreement]) }
            try await wait { AddressStatusFixture.requests.count == 1 }
            let authoritative = Task { try await service.status(for: disagreement, forceRefresh: true) }
            _ = try await negativeBatch.value
            let verified = try await authoritative.value
            precondition(verified == .used && service.cachedStatus(for: disagreement) == .used)
            precondition(AddressStatusFixture.requests.map { $0.0 } == ["POST", "GET"])

            let offlineCandidate = prefix + "offline-candidate"
            AddressStatusFixture.configure(failing: true)
            do {
                _ = try await FreshReceiveAddressSelection.index(in: [offlineCandidate], cachedIndex: 0,
                    isLocallyUsed: { _ in false },
                    verifyCandidate: { try await service.status(for: $0, forceRefresh: true) == .fresh },
                    fetchActive: { _ in [] })
                preconditionFailure("Failed count verification selected an address as Fresh")
            } catch {}
            precondition(service.cachedStatus(for: offlineCandidate) == nil)
            AddressStatusFixture.configure()
            let recoveredCandidate = try await FreshReceiveAddressSelection.index(in: [offlineCandidate], cachedIndex: 0,
                isLocallyUsed: { _ in false },
                verifyCandidate: { try await service.status(for: $0, forceRefresh: true) == .fresh },
                fetchActive: { _ in [] })
            precondition(recoveredCandidate == 0)

        }
        AddressStatusFixture.configure()
        let visibleRows = (0..<12).map { "kaspa:visible-row-" + String($0) }
        let queries = visibleRows.map { address in Task { try await service.status(for: address) } }
        for query in queries { let status = try await query.value; precondition(status == .fresh) }
        precondition(AddressStatusFixture.requests.count == visibleRows.count)
        precondition(AddressStatusFixture.maximumConcurrent <= 4 && AddressStatusFixture.maximumConcurrent > 1)

        // Identical suffixes on different networks must remain independent.
        AddressStatusFixture.configure(counts: ["kaspa:network-isolation": 1])
        _ = try await service.status(for: "kaspa:network-isolation")
        let independent = try await service.status(for: "kaspatest:network-isolation")
        precondition(independent == .fresh)

        // Locked/corrupt storage must never be replaced or interpreted as an empty Used set.
        let savedBytes = try Data(contentsOf: root.appending(path: "verified-address-usage-v1.json"))
        let locked = ProtectedWalletStorage(directoryURL: root, readData: { _ in throw CocoaError(.fileReadNoPermission) })
        let blocked = AddressUsageChecker(session: session, storage: locked)
        AddressStatusFixture.configure()
        do { _ = try await blocked.status(for: "kaspa:verified-used"); preconditionFailure("Unreadable Used cache was ignored") } catch {}
        precondition(AddressStatusFixture.requests.isEmpty)
        let bytesAfterFailure = try Data(contentsOf: root.appending(path: "verified-address-usage-v1.json"))
        precondition(bytesAfterFailure == savedBytes)
        session.invalidateAndCancel()
        print("PASS: permanent Used/restart/no-refresh, 30-second Fresh expiry, verified selection through conflicting batch/count responses, shared QR/list proof, overlapping requests, partial/offline retries, network isolation and protected-storage safety")
    }
}
