// Host-only checks of the production selector and cached/coalesced API checker.
import Foundation

final class UsageProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var count = 0
    static var requests: Int { lock.lock(); defer { lock.unlock() }; return count }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.count += 1; Self.lock.unlock()
        let failure = request.url!.absoluteString.contains("failure")
        let used = request.url!.absoluteString.contains("used")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: failure ? 503 : 200,
                httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client!.urlProtocol(self, didLoad: Data("{\"total\":\(used ? 1 : 0)}".utf8))
            client!.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct FreshReceiveAddressChecks {
    @MainActor static func main() async throws {
        let addresses = (1...16).map { "address-\($0)" }
        let used = Set((1...10).map { addresses[$0-1] } + (12...15).map { addresses[$0-1] })
        var batchedRequests = 0
        let first = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: nil,
            isLocallyUsed: { _ in false }, verifyCandidate: { $0 == "address-11" },
            fetchActive: { queried in
                precondition(queried == addresses); batchedRequests += 1; return used
            })
        precondition(first == 10 && batchedRequests == 1) // Displayed Receive 11, not 16.
        let cached = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: 10,
            isLocallyUsed: { _ in false }, verifyCandidate: { $0 == "address-11" },
            fetchActive: { _ in fatalError("Fresh cached candidate must avoid a batch") })
        precondition(cached == 10)
        let advanced = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: 10,
            isLocallyUsed: { _ in false }, verifyCandidate: { $0 == "address-16" },
            fetchActive: { _ in used.union(["address-11"]) })
        precondition(advanced == 15)
        let reserved = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: 10,
            isLocallyUsed: { $0 == "address-11" },
            verifyCandidate: { candidate in
                precondition(candidate != "address-11"); return candidate == "address-16"
            },
            fetchActive: { _ in used })
        precondition(reserved == 15)
        let allUsed = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: nil,
            isLocallyUsed: { _ in false }, verifyCandidate: { _ in false }, fetchActive: { Set($0) })
        precondition(allUsed == nil)
        do {
            _ = try await FreshReceiveAddressSelection.index(in: addresses, cachedIndex: nil,
                isLocallyUsed: { _ in false }, verifyCandidate: { _ in false },
                fetchActive: { _ in throw URLError(.notConnectedToInternet) })
            preconditionFailure("An unavailable API cannot establish a fresh address")
        } catch is URLError {}
        for chain in ["receive", "change"] {
            let pool = (1...8).map { "\(chain)-\($0)" }
            var verified: [String] = []
            let result = try await FreshReceiveAddressSelection.firstVerifiedIndex(
                in: pool, isKnownUsed: { Set(pool.prefix(5)).contains($0) },
                verifyCandidate: { verified.append($0); return true })
            precondition(result == 5 && verified == [pool[5]])
            do {
                _ = try await FreshReceiveAddressSelection.firstVerifiedIndex(
                    in: pool, isKnownUsed: { _ in false },
                    verifyCandidate: { _ in throw URLError(.notConnectedToInternet) })
                preconditionFailure("An unverified earlier address must stop the jump")
            } catch is URLError {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UsageProtocol.self]
        let session = URLSession(configuration: config)
        let storage = ProtectedWalletStorage(directoryURL: FileManager.default.temporaryDirectory
            .appending(path: "AddressUsageChecks-" + UUID().uuidString, directoryHint: .isDirectory))
        var clock = Date()
        let checker = AddressUsageChecker(session: session, storage: storage, now: { clock })
        async let one = checker.status(for: "kaspa:fresh")
        async let two = checker.status(for: "kaspa:fresh")
        let results = try await (one,two)
        precondition(results.0 == .fresh && results.1 == .fresh)
        precondition(UsageProtocol.requests == 1)
        let again = try await checker.status(for: "kaspa:fresh")
        precondition(again == .fresh && UsageProtocol.requests == 1)
        _ = try await checker.status(for: "kaspa:used")
        _ = try await checker.status(for: "kaspa:used")
        precondition(UsageProtocol.requests == 2)
        _ = try await checker.status(for: "kaspa:used", forceRefresh: true)
        precondition(UsageProtocol.requests == 2)
        for _ in 0..<2 {
            do {
                _ = try await checker.status(for: "kaspa:failure")
                preconditionFailure("Failed responses cannot be cached as fresh")
            } catch {}
        }
        precondition(UsageProtocol.requests == 4)
        clock.addTimeInterval(30)
        precondition(checker.cachedStatus(for: "kaspa:fresh") == nil)
        precondition(checker.cachedStatus(for: "kaspa:used") == .used)
        precondition(UsageProtocol.requests == 4)
        let refreshed = try await checker.status(for: "kaspa:fresh", forceRefresh: true)
        precondition(refreshed == .fresh && UsageProtocol.requests == 5)
        session.invalidateAndCancel()
        print("Passed earliest-gap selection (Receive 11), cached fast path, used/local-reserved advancement, all-used/offline behavior, request coalescing, caching, and retry checks")
    }
}
