import Foundation

private final class DiscoveryFixture: URLProtocol, @unchecked Sendable {
    enum Mode { case healthy, timeout, gateway, denied, offline, incomplete, malformed, failedProbe, cancelled, throttled }
    private static let lock = NSLock()
    private static var mode: Mode = .healthy
    private static var used = Set<String>()
    private static var requests: [URLRequest] = []
    private static var concurrent = 0
    private static var peak = 0
    private static var batches = 0
    static func reset(_ value: Mode, used: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        mode = value; self.used = used; requests = []; concurrent = 0; peak = 0; batches = 0
    }
    static func recorded() -> ([URLRequest], Int) {
        lock.lock(); defer { lock.unlock() }; return (requests, peak)
    }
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
        Self.lock.lock()
        let mode = Self.mode, used = Self.used
        Self.requests.append(request)
        let batch = request.url!.path == "/addresses/active"
        if batch { Self.batches += 1 }
        let batchNumber = Self.batches
        if !batch { Self.concurrent += 1; Self.peak = max(Self.peak, Self.concurrent) }
        Self.lock.unlock()
        var status = 200
        var object: Any = []
        var failure: URLError?
        if batch {
            let addresses = (try! JSONSerialization.jsonObject(with: body()) as! [String: [String]])["addresses"]!
            switch mode {
            case .timeout, .failedProbe, .malformed: if batchNumber == 1 { failure = URLError(.timedOut) }
            case .gateway: if batchNumber == 1 { status = 504 }
            case .denied: status = 401
            case .offline: failure = URLError(.notConnectedToInternet)
            case .cancelled: failure = URLError(.cancelled)
            case .throttled: if batchNumber == 1 { status = 429 }
            default: break
            }
            let rows = addresses.map { ["address": $0, "active": used.contains($0)] as [String: Any] }
            object = mode == .incomplete ? Array(rows.dropLast()) : rows
        } else {
            let address = request.url!.pathComponents[2]
            object = used.contains(address) ? [["transaction_id": String(repeating: "a", count: 64)]] : []
            if mode == .failedProbe { status = 400 }
            if mode == .malformed { object = [["transaction_id": "bad-id"]] }
        }
        // Asynchronous replies exercise the actual bounded task group.
        let output = try! JSONSerialization.data(withJSONObject: object)
        let resultStatus = status, resultFailure = failure
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.002) { [self] in
            if !batch { Self.lock.lock(); Self.concurrent -= 1; Self.lock.unlock() }
            if let resultFailure { client?.urlProtocol(self, didFailWithError: resultFailure); return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: resultStatus,
                httpVersion: nil, headerFields: resultStatus == 429 ? ["Retry-After": "1"] : nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: output)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}

@main struct AddressDiscoveryChecks {
    @MainActor static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DiscoveryFixture.self]
        let session = URLSession(configuration: config)
        let client = TransactionHistoryClient(session: session, pause: { _ in })
        for network in KaspaNetwork.allCases {
            let receive = (0..<512).map { network.addressPrefix + "receive\($0)" }
            let change = (0..<512).map { network.addressPrefix + "change\($0)" }
            let all = receive + change
            // Spent-only mining activity and a distant change address must be kept.
            let used: Set<String> = [receive[0], receive[16], receive[301], change[187]]
            var profile = WalletProfile(name: "Mining", kpub: "public-fixture", network: network.rawValue,
                receiveAddresses: Array(receive.prefix(20)), changeAddresses: Array(change.prefix(20)), addressFormat: .kip22)
            profile.requiresInitialDiscovery = true
            for mode in [DiscoveryFixture.Mode.healthy, .timeout, .gateway, .throttled] {
                DiscoveryFixture.reset(mode, used: used)
                let discovered = try await WalletSyncService.discoverHistoricalAddresses(profile: profile,
                    extendAddresses: { p, r, c in
                        precondition(p == profile && r == 492 && c == 492)
                        return WalletImportResult(kpub: profile.kpub, receiveAddresses: receive, changeAddresses: change)
                    }, activityLookup: { n, addresses in
                        try await client.activeAddresses(in: addresses, network: n, recoverSlowBatches: true)
                    })
                precondition(discovered.profile.isKip22Wallet)
                precondition(discovered.profile.nextReceiveIndex == 302 && discovered.profile.nextChangeIndex == 188)
                precondition(discovered.profile.receiveAddresses.count == 352 && discovered.profile.changeAddresses.count == 238)
                precondition(discovered.profile.earliestFreshReceiveIndex == 1)
                let (requests, peak) = DiscoveryFixture.recorded()
                let probes = requests.filter { $0.httpMethod != "POST" }
                let failedBatch = mode == .timeout || mode == .gateway
                precondition(probes.count == (failedBatch ? 250 : 0))
                precondition(peak <= 4)
                for probe in probes {
                    precondition(probe.url!.host == (network == .mainnet ? "api.kaspa.org" : "api-tn10.kaspa.org"))
                    let query = URLComponents(url: probe.url!, resolvingAgainstBaseURL: false)!.queryItems!
                    precondition(query.contains(URLQueryItem(name: "limit", value: "1")))
                    precondition(query.contains(URLQueryItem(name: "fields", value: "transaction_id")))
                    precondition(query.contains(URLQueryItem(name: "resolve_previous_outpoints", value: "no")))
                }
                precondition(profile.requiresInitialDiscovery && profile.lastHistoricalDiscoveryAt == nil)
            }
            for mode in [DiscoveryFixture.Mode.denied, .offline, .incomplete, .malformed, .failedProbe, .cancelled] {
                DiscoveryFixture.reset(mode, used: used)
                do {
                    _ = try await client.activeAddresses(in: all, network: network, recoverSlowBatches: true)
                    preconditionFailure("Incomplete discovery must not succeed")
                } catch {
                    if [.denied, .offline, .incomplete, .cancelled].contains(mode) {
                        precondition(DiscoveryFixture.recorded().0.allSatisfy { $0.httpMethod == "POST" })
                    }
                }
            }
            // Existing consumers retain their original retry policy and no probes.
            DiscoveryFixture.reset(.timeout, used: used)
            let legacy = try await client.activeAddresses(in: all, network: network)
            precondition(legacy == used && DiscoveryFixture.recorded().0.allSatisfy { $0.httpMethod == "POST" })
            print("PASS \(network.rawValue): 1,024-address mining discovery, timeout/gateway recovery, 50-address buffers, four-probe bound, rate-limit retry, failure/cancellation rejection and unchanged default lookups")
        }
    }
}
