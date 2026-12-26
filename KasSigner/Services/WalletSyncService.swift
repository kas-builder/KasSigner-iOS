import Foundation
import Network

struct IndexedTransaction: Decodable, Sendable {
    let transactionID: String?
    let blockTime: Int64?
    let isAccepted: Bool?
    let acceptingBlockTime: Int64?
    let acceptingBlockBlueScore: UInt64?
    let inputs: [IndexedTransactionInput]?
    let outputs: [IndexedTransactionOutput]?

    enum CodingKeys: String, CodingKey {
        case transactionID = "transaction_id"
        case blockTime = "block_time"
        case isAccepted = "is_accepted"
        case acceptingBlockTime = "accepting_block_time"
        case acceptingBlockBlueScore = "accepting_block_blue_score"
        case inputs
        case outputs
    }
}

private struct VirtualBlueScoreResponse: Decodable {
    let blueScore: UInt64
}

struct IndexedTransactionInput: Decodable, Sendable {
    let previousOutpointHash: String?
    let previousOutpointIndex: UInt32?
    let previousOutpointAddress: String?
    let previousOutpointAmount: UInt64?

    enum CodingKeys: String, CodingKey {
        case previousOutpointHash = "previous_outpoint_hash"
        case previousOutpointIndex = "previous_outpoint_index"
        case previousOutpointAddress = "previous_outpoint_address"
        case previousOutpointAmount = "previous_outpoint_amount"
    }

    init(
        previousOutpointHash: String? = nil,
        previousOutpointIndex: UInt32? = nil,
        previousOutpointAddress: String?,
        previousOutpointAmount: UInt64?
    ) {
        self.previousOutpointHash = previousOutpointHash
        self.previousOutpointIndex = previousOutpointIndex
        self.previousOutpointAddress = previousOutpointAddress
        self.previousOutpointAmount = previousOutpointAmount
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        previousOutpointHash = try container.decodeIfPresent(
            String.self,
            forKey: .previousOutpointHash
        )
        if let numericIndex = try? container.decodeIfPresent(
            UInt32.self,
            forKey: .previousOutpointIndex
        ) {
            previousOutpointIndex = numericIndex
        } else if let stringIndex = try? container.decodeIfPresent(
            String.self,
            forKey: .previousOutpointIndex
        ) {
            previousOutpointIndex = UInt32(stringIndex)
        } else {
            previousOutpointIndex = nil
        }
        previousOutpointAddress = try container.decodeIfPresent(
            String.self,
            forKey: .previousOutpointAddress
        )
        previousOutpointAmount = try container.decodeIfPresent(
            UInt64.self,
            forKey: .previousOutpointAmount
        )
    }
}

struct IndexedTransactionOutput: Decodable, Sendable {
    let amount: UInt64
    let scriptPublicKeyAddress: String?

    enum CodingKeys: String, CodingKey {
        case amount
        case scriptPublicKeyAddress = "script_public_key_address"
    }
}

struct TransactionGraphInput: Identifiable, Codable, Equatable, Sendable {
    let outpoint: String
    let address: String?
    let amountSompi: UInt64?

    var id: String { outpoint }
}

struct TransactionGraphOutput: Identifiable, Codable, Equatable, Sendable {
    let index: Int
    let address: String?
    let amountSompi: UInt64

    var id: Int { index }
}

struct TransactionGraphDetails: Codable, Equatable, Sendable {
    let transactionID: String
    let inputs: [TransactionGraphInput]
    let outputs: [TransactionGraphOutput]
    let feeSompi: UInt64?

    var hasUnresolvedDetails: Bool {
        inputs.contains {
            !($0.address.map(TransactionGraphAddress.hasPlausibleFormat) ?? false)
                || $0.amountSompi == nil
        } || outputs.contains {
            !($0.address.map(TransactionGraphAddress.hasPlausibleFormat) ?? false)
        }
    }
}

enum TransactionGraphAddress {
    private static let alphabet = Set("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    static func hasPlausibleFormat(_ address: String) -> Bool {
        let normalized = address.lowercased()
        let prefix: String
        if normalized.hasPrefix("kaspa:") {
            prefix = "kaspa:"
        } else if normalized.hasPrefix("kaspatest:") {
            prefix = "kaspatest:"
        } else {
            return false
        }
        let payload = normalized.dropFirst(prefix.count)
        return payload.count > 8 && payload.allSatisfy { alphabet.contains($0) }
    }
}

struct TransactionHistorySyncResult {
    let transactions: [WalletTransaction]
    let graphs: [TransactionGraphDetails]
}

private struct ActiveAddressRequest: Codable {
    let addresses: [String]
}

private struct ActiveAddressResponse: Decodable {
    let address: String
    let active: Bool
}

/// Request contracts shared by discovery and the network-specific history work.
/// These endpoints were checked against each network's published API schema.
enum KaspaIndexerAPI {
    static func baseURL(network: KaspaNetwork) -> URL {
        URL(string: network == .testnet10 ? "https://api-tn10.kaspa.org" : "https://api.kaspa.org")!
    }

    static func activityRequests(addresses: [String], network: KaspaNetwork, batchSize: Int = 250) throws -> [URLRequest] {
        guard (1...250).contains(batchSize) else { throw TransactionHistoryError.invalidResponse }
        var seen = Set<String>()
        let addresses = addresses.map { $0.lowercased() }.filter { seen.insert($0).inserted }
        guard addresses.allSatisfy({ $0.hasPrefix(network.addressPrefix) }) else {
            throw TransactionHistoryError.invalidResponse
        }
        return try stride(from: 0, to: addresses.count, by: batchSize).map { start in
            var request = URLRequest(url: baseURL(network: network).appending(path: "addresses/active"))
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(ActiveAddressRequest(
                addresses: Array(addresses[start..<min(start + batchSize, addresses.count)])
            ))
            return request
        }
    }

    static func historyPage(address: String, network: KaspaNetwork, before: String? = nil, limit: Int = 500) -> URLRequest {
        var components = URLComponents(url: baseURL(network: network).appending(path: "addresses")
            .appending(path: address).appending(path: "full-transactions-page"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "limit", value: String(limit)),
                                URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        if let before { components.queryItems?.append(URLQueryItem(name: "before", value: before)) }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 30
        return request
    }

    static func transaction(id: String, network: KaspaNetwork) -> URLRequest {
        var components = URLComponents(url: baseURL(network: network).appending(path: "transactions")
            .appending(path: id.lowercased()), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 15
        return request
    }

    static func transactionSearch(ids: [String], network: KaspaNetwork) throws -> URLRequest {
        var components = URLComponents(url: baseURL(network: network).appending(path: "transactions/search"),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "resolve_previous_outpoints", value: "light")]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(TransactionSearchRequest(transactionIds: ids.map { $0.lowercased() }))
        return request
    }
}

/// Testnet 10-only historical activity lookup. A partial response must never
/// turn an unknown address into a supposedly fresh address during restoration.
struct Testnet10AddressActivityClient {
    let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func activeAddresses(in addresses: [String]) async throws -> Set<String> {
        var active = Set<String>()
        for request in try Self.requests(for: addresses) {
            try Task.checkCancellation()
            let expected = Set(try JSONDecoder().decode(ActiveAddressRequest.self, from: request.httpBody!).addresses)
            let (data, response) = try await session.data(for: request)
            try Self.validate(response)
            let entries = try JSONDecoder().decode([ActiveAddressResponse].self, from: data)
            guard entries.count == expected.count,
                  Set(entries.map { $0.address.lowercased() }) == expected else {
                throw TransactionHistoryError.incompleteAddressActivity
            }
            active.formUnion(entries.filter(\.active).map { $0.address.lowercased() })
        }
        return active
    }

    static func requests(for addresses: [String]) throws -> [URLRequest] {
        try KaspaIndexerAPI.activityRequests(addresses: addresses, network: .testnet10)
    }

    static func activeAddresses(from data: Data) throws -> Set<String> {
        let entries = try JSONDecoder().decode([ActiveAddressResponse].self, from: data)
        return Set(entries.filter(\.active).map { $0.address.lowercased() })
    }

    static func validate(_ response: URLResponse) throws {
        guard let response = response as? HTTPURLResponse else { throw TransactionHistoryError.invalidResponse }
        guard (200..<300).contains(response.statusCode) else { throw TransactionHistoryError.server(response.statusCode) }
    }
}

/// Looks up the confirmed spender of a time-locked vault's exact funding output.
/// This is used only when the configured node no longer returns that output as
/// unspent, so ordinary refreshes remain on the node-backed UTXO path.
struct Testnet10TimeLockedSpendClient {
    private static let baseURL = URL(string: "https://api-tn10.kaspa.org")!

    func confirmedClaimTransactionID(
        fundingTransactionID: String,
        fundingOutputIndex: UInt32?,
        vaultAddress: String,
        destinationAddress: String,
        amountSompi: UInt64,
        maximumFeeSompi: UInt64
    ) async throws -> String? {
        let normalizedFundingID = fundingTransactionID.lowercased()
        guard Self.isTransactionID(normalizedFundingID) else {
            throw TransactionHistoryError.invalidResponse
        }

        let outputIndex: UInt32
        if let fundingOutputIndex {
            outputIndex = fundingOutputIndex
        } else {
            // Older recovery files did not save the output index. Recover it
            // from the funding transaction by its unique address and amount.
            let funding = try await fetchTransaction(normalizedFundingID)
            let matchingOutputs = (funding.outputs ?? []).enumerated().filter {
                $0.element.scriptPublicKeyAddress?.caseInsensitiveCompare(vaultAddress) == .orderedSame
                    && $0.element.amount == amountSompi
            }
            guard matchingOutputs.count == 1,
                  let index = UInt32(exactly: matchingOutputs[0].offset) else {
                throw TransactionHistoryError.invalidResponse
            }
            outputIndex = index
        }

        let transactions = try await fetchRecentTransactions(for: vaultAddress)
        return Testnet10TimeLockedClaimVerifier.confirmedClaimTransactionID(
            in: transactions,
            fundingTransactionID: normalizedFundingID,
            fundingOutputIndex: outputIndex,
            destinationAddress: destinationAddress,
            amountSompi: amountSompi,
            maximumFeeSompi: maximumFeeSompi
        )
    }

    private func fetchTransaction(_ transactionID: String) async throws -> IndexedTransaction {
        let url = Self.baseURL.appending(path: "transactions").appending(path: transactionID)
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        try Testnet10AddressActivityClient.validate(response)
        return try JSONDecoder().decode(IndexedTransaction.self, from: data)
    }

    private func fetchRecentTransactions(for address: String) async throws -> [IndexedTransaction] {
        let url = Self.baseURL
            .appending(path: "addresses")
            .appending(path: address)
            .appending(path: "full-transactions-page")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw TransactionHistoryError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "limit", value: "100"),
            URLQueryItem(name: "resolve_previous_outpoints", value: "light")
        ]
        guard let pageURL = components.url else {
            throw TransactionHistoryError.invalidResponse
        }
        var request = URLRequest(url: pageURL)
        request.timeoutInterval = 20
        let (data, response) = try await URLSession.shared.data(for: request)
        try Testnet10AddressActivityClient.validate(response)
        return try JSONDecoder().decode([IndexedTransaction].self, from: data)
    }

    private static func isTransactionID(_ value: String) -> Bool {
        value.count == 64 && value.allSatisfy(\.isHexDigit)
    }
}

enum Testnet10TimeLockedClaimVerifier {
    static func confirmedClaimTransactionID(
        in transactions: [IndexedTransaction],
        fundingTransactionID: String,
        fundingOutputIndex: UInt32,
        destinationAddress: String,
        amountSompi: UInt64,
        maximumFeeSompi: UInt64
    ) -> String? {
        let fundingID = fundingTransactionID.lowercased()
        let destination = destinationAddress.lowercased()
        let matches = transactions.compactMap { transaction -> String? in
            guard transaction.isAccepted == true,
                  let transactionID = transaction.transactionID?.lowercased(),
                  transactionID.count == 64,
                  transactionID.allSatisfy(\.isHexDigit),
                  let inputs = transaction.inputs,
                  inputs.count == 1,
                  let input = inputs.first,
                  input.previousOutpointHash?.lowercased() == fundingID,
                  input.previousOutpointIndex == fundingOutputIndex,
                  let outputs = transaction.outputs,
                  outputs.count == 1,
                  let output = outputs.first,
                  output.scriptPublicKeyAddress?.lowercased() == destination,
                  output.amount > 0,
                  output.amount <= amountSompi,
                  amountSompi - output.amount <= maximumFeeSompi else {
                return nil
            }
            return transactionID
        }
        return Set(matches).count == 1 ? matches.first : nil
    }
}

private struct TransactionSearchRequest: Encodable {
    let transactionIds: [String]
}

private enum TransactionHistoryError: LocalizedError {
    case unsupportedNetwork
    case invalidResponse
    case incompleteAddressActivity
    case incompleteHistory
    case discoveryRangeExceeded
    case server(Int)
    case rateLimited

    var errorDescription: String? {
        switch self {
        case .unsupportedNetwork:
            "The account network is not supported by the transaction-history service."
        case .invalidResponse:
            "The transaction history service returned an invalid response."
        case .incompleteAddressActivity:
            "The address-history service returned incomplete activity data. Retry discovery; address indexes have not been reset."
        case .incompleteHistory:
            "The history service returned incomplete pagination. Retry synchronization; the saved history has been kept."
        case .discoveryRangeExceeded:
            "This account exceeds the supported 512-address discovery range. Existing addresses have been kept."
        case .server(let status):
            "The transaction history service returned HTTP \(status)."
        case .rateLimited:
            "Transaction history synchronization will retry shortly."
        }
    }
}

struct TransactionHistoryClient: Sendable {
    private let baseURL = KaspaIndexerAPI.baseURL(network: .mainnet)
    private let session: URLSession
    private let pause: @Sendable (TimeInterval) async throws -> Void

    init(session: URLSession = .shared,
         pause: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.session = session
        self.pause = pause
    }

    func virtualBlueScore(network: KaspaNetwork = .mainnet) async throws -> UInt64 {
        let scoreBaseURL = network == .testnet10
            ? URL(string: "https://api-tn10.kaspa.org")! : baseURL
        let request = URLRequest(
            url: scoreBaseURL.appending(path: "info/virtual-chain-blue-score")
        )
        let (data, _) = try await data(for: request)
        return try JSONDecoder().decode(
            VirtualBlueScoreResponse.self,
            from: data
        ).blueScore
    }

    func transactions(
        for profile: WalletProfile,
        progress: (@MainActor @Sendable (
            _ completed: Int,
            _ total: Int,
            _ isRetryingThrottledAddresses: Bool
        ) -> Void)? = nil
    ) async throws -> TransactionHistorySyncResult {
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else {
            throw TransactionHistoryError.unsupportedNetwork
        }

        let addresses = Array(Set(profile.receiveAddresses + profile.changeAddresses)).sorted()
        guard !addresses.isEmpty else {
            return TransactionHistorySyncResult(transactions: [], graphs: [])
        }
        let activeAddresses = try await activeAddresses(in: addresses, network: network, batchSize: profile.isTangemWallet ? 50 : 250).sorted()
        guard !activeAddresses.isEmpty else {
            return TransactionHistorySyncResult(transactions: [], graphs: [])
        }

        var indexedTransactions: [IndexedTransaction] = []
        let maximumConcurrentRequests = 3
        var nextAddressIndex = 0
        var completedAddressCount = 0
        await progress?(0, activeAddresses.count, false)
        var throttledAddresses: [String] = []

        try await withThrowingTaskGroup(
            of: (transactions: [IndexedTransaction], throttledAddress: String?).self
        ) { group in
            func enqueueNextAddress() {
                guard nextAddressIndex < activeAddresses.count else { return }
                let address = activeAddresses[nextAddressIndex]
                nextAddressIndex += 1
                group.addTask {
                    do {
                        return (try await fetchTransactions(for: address, network: network), nil)
                    } catch TransactionHistoryError.rateLimited {
                        return ([], address)
                    }
                }
            }

            for _ in 0..<min(maximumConcurrentRequests, activeAddresses.count) {
                enqueueNextAddress()
            }

            while let result = try await group.next() {
                try Task.checkCancellation()
                if let throttledAddress = result.throttledAddress {
                    throttledAddresses.append(throttledAddress)
                } else {
                    indexedTransactions.append(contentsOf: result.transactions)
                    completedAddressCount += 1
                    await progress?(completedAddressCount, activeAddresses.count, false)
                }
                enqueueNextAddress()
            }
        }

        // Preserve completed requests and retry only throttled addresses after
        // a cooldown. Healthy imports never enter this slower path.
        for retryRound in 0..<2 where !throttledAddresses.isEmpty {
            await progress?(completedAddressCount, activeAddresses.count, true)
            try await pause(retryRound == 0 ? 15 : 30)

            var stillThrottled: [String] = []
            for address in throttledAddresses {
                try Task.checkCancellation()
                do {
                    indexedTransactions.append(
                        contentsOf: try await fetchTransactions(for: address, network: network)
                    )
                    completedAddressCount += 1
                    await progress?(completedAddressCount, activeAddresses.count, true)
                } catch TransactionHistoryError.rateLimited {
                    stillThrottled.append(address)
                }
            }
            throttledAddresses = stillThrottled
        }

        guard throttledAddresses.isEmpty else {
            throw TransactionHistoryError.rateLimited
        }

        let graphs = indexedTransactions.compactMap { indexed -> TransactionGraphDetails? in
            guard indexed.inputs != nil,
                  indexed.outputs != nil,
                  let transactionID = indexed.transactionID else { return nil }
            return try? makeTransactionGraph(indexed, fallbackID: transactionID)
        }
        let uniqueGraphs = Dictionary(
            graphs.map { ($0.transactionID, $0) },
            uniquingKeysWith: { first, _ in first }
        ).values.sorted { $0.transactionID < $1.transactionID }

        return TransactionHistorySyncResult(
            transactions: mapTransactions(
                indexedTransactions,
                profileID: profile.id,
                receiveAddresses: Set(profile.receiveAddresses),
                changeAddresses: Set(profile.changeAddresses)
            ),
            graphs: uniqueGraphs
        )
    }

    func transaction(
        id: String,
        for profile: WalletProfile,
        bypassCache: Bool = false
    ) async throws -> WalletTransaction? {
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else { return nil }
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return nil }
        var request = KaspaIndexerAPI.transaction(id: normalizedID, network: network)
        if bypassCache {
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
            request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        }
        let (data, _) = try await data(for: request)
        let indexed = try JSONDecoder().decode(IndexedTransaction.self, from: data)
        guard indexed.transactionID?.lowercased() == normalizedID else { throw TransactionHistoryError.invalidResponse }
        return mapTransactions(
            [indexed],
            profileID: profile.id,
            receiveAddresses: Set(profile.receiveAddresses),
            changeAddresses: Set(profile.changeAddresses)
        ).first
    }

    func transactionGraph(
        id: String,
        for profile: WalletProfile
    ) async throws -> TransactionGraphDetails? {
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else {
            throw TransactionHistoryError.unsupportedNetwork
        }
        let normalizedID = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return nil }

        let request = KaspaIndexerAPI.transaction(id: normalizedID, network: network)
        let (data, _) = try await data(for: request)
        let indexed = try JSONDecoder().decode(IndexedTransaction.self, from: data)
        if let responseID = indexed.transactionID,
           responseID.lowercased() != normalizedID {
            throw TransactionHistoryError.invalidResponse
        }
        return try makeTransactionGraph(indexed, fallbackID: normalizedID)
    }

    func makeTransactionGraph(
        _ indexed: IndexedTransaction,
        fallbackID: String
    ) throws -> TransactionGraphDetails {
        guard let indexedInputs = indexed.inputs,
              let indexedOutputs = indexed.outputs else {
            throw TransactionHistoryError.invalidResponse
        }
        let inputs = indexedInputs.enumerated().map { offset, input in
            let hash = input.previousOutpointHash?.lowercased()
            let outpoint: String
            if let hash, let index = input.previousOutpointIndex {
                outpoint = "\(hash):\(index)"
            } else {
                outpoint = "input-\(offset)"
            }
            return TransactionGraphInput(
                outpoint: outpoint,
                address: input.previousOutpointAddress,
                amountSompi: input.previousOutpointAmount
            )
        }
        let outputs = indexedOutputs.enumerated().map { index, output in
            TransactionGraphOutput(
                index: index,
                address: output.scriptPublicKeyAddress,
                amountSompi: output.amount
            )
        }
        let totalInput = inputs.compactMap(\.amountSompi).reduce(UInt64(0), &+)
        let hasEveryInputAmount = inputs.allSatisfy { $0.amountSompi != nil }
        let totalOutput = outputs.reduce(UInt64(0)) { $0 &+ $1.amountSompi }
        let fee = hasEveryInputAmount && totalInput >= totalOutput
            ? totalInput - totalOutput
            : nil

        return TransactionGraphDetails(
            transactionID: indexed.transactionID?.lowercased() ?? fallbackID,
            inputs: inputs,
            outputs: outputs,
            feeSompi: fee
        )
    }

    func transactions(
        ids: [String],
        for profile: WalletProfile
    ) async throws -> [WalletTransaction] {
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else { return [] }
        let uniqueIDs = Array(Set(ids.map { $0.lowercased() })).prefix(32)
        guard !uniqueIDs.isEmpty else { return [] }

        let request = try KaspaIndexerAPI.transactionSearch(ids: Array(uniqueIDs), network: network)
        let (data, _) = try await data(for: request)
        let indexed = try JSONDecoder().decode([IndexedTransaction].self, from: data)
        return mapTransactions(
            indexed,
            profileID: profile.id,
            receiveAddresses: Set(profile.receiveAddresses),
            changeAddresses: Set(profile.changeAddresses)
        )
    }

    func recentTransactions(
        for addresses: [String],
        spending outpointIDs: Set<String>,
        profile: WalletProfile
    ) async throws -> [WalletTransaction] {
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else { return [] }
        let uniqueAddresses = Array(Set(addresses)).sorted()
        guard !uniqueAddresses.isEmpty else { return [] }

        var indexed: [IndexedTransaction] = []
        for address in uniqueAddresses {
            indexed.append(contentsOf: try await fetchRecentTransactions(for: address, network: network))
        }
        let matching = indexed.filter { transaction in
            (transaction.inputs ?? []).contains { input in
                guard let hash = input.previousOutpointHash?.lowercased(),
                      let index = input.previousOutpointIndex else { return false }
                return outpointIDs.contains("\(hash):\(index)")
            }
        }
        return mapTransactions(
            matching,
            profileID: profile.id,
            receiveAddresses: Set(profile.receiveAddresses),
            changeAddresses: Set(profile.changeAddresses)
        )
    }

    func activeAddresses(in addresses: [String], network: KaspaNetwork = .mainnet, batchSize: Int = 250) async throws -> Set<String> {
        var active = Set<String>()
        for request in try KaspaIndexerAPI.activityRequests(addresses: addresses, network: network, batchSize: batchSize) {
            try Task.checkCancellation()
            let expected = Set(try JSONDecoder().decode(ActiveAddressRequest.self, from: request.httpBody!).addresses)
            let (bytes, _) = try await data(for: request)
            let entries = try JSONDecoder().decode([ActiveAddressResponse].self, from: bytes)
            guard entries.count == expected.count, Set(entries.map { $0.address.lowercased() }) == expected else {
                throw TransactionHistoryError.incompleteAddressActivity
            }
            active.formUnion(entries.filter(\.active).map { $0.address.lowercased() })
        }
        return active
    }

    private func fetchTransactions(for address: String, network: KaspaNetwork) async throws -> [IndexedTransaction] {
        var before: String?
        var seenCursors = Set<String>()
        var transactions: [IndexedTransaction] = []
        for _ in 0..<100 {
            try Task.checkCancellation()
            let request = KaspaIndexerAPI.historyPage(address: address, network: network, before: before)
            let (bytes, response) = try await data(for: request)
            guard let response = response as? HTTPURLResponse else { throw TransactionHistoryError.invalidResponse }
            let page = try JSONDecoder().decode([IndexedTransaction].self, from: bytes)
            guard page.allSatisfy({ !($0.transactionID ?? "").isEmpty && $0.inputs != nil && $0.outputs != nil }) else {
                throw TransactionHistoryError.invalidResponse
            }
            transactions.append(contentsOf: page)
            guard let next = response.value(forHTTPHeaderField: "X-Next-Page-Before"), !next.isEmpty else {
                return transactions
            }
            guard seenCursors.insert(next).inserted else { throw TransactionHistoryError.incompleteHistory }
            before = next
            try await pause(0.1)
        }
        throw TransactionHistoryError.incompleteHistory
    }

    private func fetchRecentTransactions(for address: String, network: KaspaNetwork) async throws -> [IndexedTransaction] {
        let request = KaspaIndexerAPI.historyPage(address: address, network: network, limit: 25)
        let (bytes, _) = try await data(for: request)
        return try JSONDecoder().decode([IndexedTransaction].self, from: bytes)
    }

    private func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        var lastError: Error = TransactionHistoryError.invalidResponse
        for attempt in 0..<6 {
            let result: (Data, URLResponse)
            do {
                result = try await session.data(for: request)
            } catch {
                lastError = error
                guard attempt < 5, isTransientTransportError(error) else {
                    throw error
                }
                try await pause(TimeInterval(min(1 << attempt, 15)))
                continue
            }

            guard let response = result.1 as? HTTPURLResponse else {
                throw TransactionHistoryError.invalidResponse
            }

            if response.statusCode == 429 || (500..<600).contains(response.statusCode) {
                lastError = response.statusCode == 429
                    ? TransactionHistoryError.rateLimited
                    : TransactionHistoryError.server(response.statusCode)
                guard attempt < 5 else { throw lastError }

                let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
                    .flatMap(TimeInterval.init)
                let fallbackDelay = TimeInterval(1 << attempt)
                let delay = min(max(retryAfter ?? fallbackDelay, 1), 15)
                try await pause(delay)
                continue
            }

            try validate(response)
            return result
        }

        throw lastError
    }

    private func isTransientTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [
            .timedOut,
            .cannotFindHost,
            .cannotConnectToHost,
            .networkConnectionLost,
            .dnsLookupFailed,
            .notConnectedToInternet,
            .resourceUnavailable
        ].contains(urlError.code)
    }

    private func validate(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TransactionHistoryError.invalidResponse
        }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw TransactionHistoryError.server(httpResponse.statusCode)
        }
    }

    func mapTransactions(
        _ indexedTransactions: [IndexedTransaction],
        profileID: UUID,
        receiveAddresses: Set<String>,
        changeAddresses: Set<String>
    ) -> [WalletTransaction] {
        let normalizedReceiveAddresses = Set(receiveAddresses.map { $0.lowercased() })
        let normalizedChangeAddresses = Set(changeAddresses.map { $0.lowercased() })
        let walletAddresses = normalizedReceiveAddresses.union(normalizedChangeAddresses)
        var mappedByID: [String: WalletTransaction] = [:]

        for transaction in indexedTransactions {
            guard let rawID = transaction.transactionID else { continue }
            let transactionID = rawID.lowercased()
            guard mappedByID[transactionID] == nil else { continue }

            let inputs = transaction.inputs ?? []
            let outputs = transaction.outputs ?? []
            let walletInputTotal = inputs.reduce(UInt64(0)) { result, input in
                guard let address = input.previousOutpointAddress,
                      walletAddresses.contains(address.lowercased()) else { return result }
                return result &+ (input.previousOutpointAmount ?? 0)
            }
            let walletOutputTotal = outputs.reduce(UInt64(0)) { result, output in
                guard let address = output.scriptPublicKeyAddress,
                      walletAddresses.contains(address.lowercased()) else { return result }
                return result &+ output.amount
            }
            guard walletInputTotal > 0 || walletOutputTotal > 0 else { continue }

            let totalInput = inputs.reduce(UInt64(0)) {
                $0 &+ ($1.previousOutpointAmount ?? 0)
            }
            let totalOutput = outputs.reduce(UInt64(0)) { $0 &+ $1.amount }
            let fee = totalInput >= totalOutput ? totalInput - totalOutput : 0
            let direction: WalletTransactionDirection = walletInputTotal > 0 ? .sent : .received
            let amount: UInt64
            let counterparty: String
            let kind: WalletTransactionKind

            if direction == .sent {
                let externalOutputs = outputs.filter {
                    guard let address = $0.scriptPublicKeyAddress else { return false }
                    return !walletAddresses.contains(address.lowercased())
                }
                if externalOutputs.isEmpty {
                    let internalDestinationOutputs = outputs.filter {
                        guard let address = $0.scriptPublicKeyAddress?.lowercased() else {
                            return false
                        }
                        return normalizedReceiveAddresses.contains(address)
                            && !normalizedChangeAddresses.contains(address)
                    }
                    amount = internalDestinationOutputs.reduce(UInt64(0)) { $0 &+ $1.amount }
                    counterparty = "Internal Transfer"
                    kind = .internalTransfer
                } else {
                    amount = externalOutputs.reduce(UInt64(0)) { $0 &+ $1.amount }
                    let addresses = Array(Set(externalOutputs.compactMap(\.scriptPublicKeyAddress)))
                    counterparty = addresses.count == 1
                        ? addresses[0]
                        : "\(addresses.count) recipients"
                    kind = .sent
                }
            } else {
                amount = walletOutputTotal
                let sourceAddresses = Array(Set(inputs.compactMap(\.previousOutpointAddress).filter {
                    !walletAddresses.contains($0.lowercased())
                }))
                counterparty = sourceAddresses.count == 1
                    ? sourceAddresses[0]
                    : sourceAddresses.isEmpty ? "Coinbase or unknown source" : "Multiple senders"
                kind = .received
            }

            let milliseconds = transaction.acceptingBlockTime ?? transaction.blockTime ?? 0
            mappedByID[transactionID] = WalletTransaction(
                profileID: profileID,
                transactionID: transactionID,
                destination: counterparty,
                amountSompi: amount,
                feeSompi: direction == .sent ? fee : 0,
                broadcastAt: milliseconds > 0
                    ? Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
                    : Date(),
                direction: direction,
                kind: kind,
                status: transaction.isAccepted != false && (transaction.isAccepted == true || transaction.acceptingBlockBlueScore != nil)
                    ? .confirmed
                    : .checking,
                acceptingBlockBlueScore: transaction.isAccepted == false ? nil : transaction.acceptingBlockBlueScore,
                reportedAcceptance: transaction.isAccepted
            )
        }

        return mappedByID.values.sorted { $0.broadcastAt > $1.broadcastAt }
    }
}

@MainActor
final class WalletSnapshotCache {

    static let shared = WalletSnapshotCache()

    private let legacyPrefix = "kassigner.walletSnapshot.v1."
    private let protectedStorage: ProtectedWalletStorage
    private let defaults: UserDefaults

    init(
        protectedStorage: ProtectedWalletStorage = .shared,
        defaults: UserDefaults = .standard
    ) {
        self.protectedStorage = protectedStorage
        self.defaults = defaults
    }

    func load(profileID: UUID) -> WalletSyncPayload? {
        let fileName = snapshotFileName(profileID: profileID)
        if let snapshot = protectedStorage.load(
            WalletSyncPayload.self,
            fileName: fileName
        ) {
            return snapshot
        }
        let legacyKey = legacyPrefix + profileID.uuidString
        guard let data = defaults.data(forKey: legacyKey),
              let snapshot = try? JSONDecoder().decode(
                  WalletSyncPayload.self,
                  from: data
              ) else { return nil }
        if protectedStorage.save(snapshot, fileName: fileName) {
            defaults.removeObject(forKey: legacyKey)
        }
        return snapshot
    }

    func save(_ snapshot: WalletSyncPayload, profileID: UUID) {
        _ = protectedStorage.save(
            snapshot,
            fileName: snapshotFileName(profileID: profileID)
        )
    }

    func remove(profileID: UUID) {
        protectedStorage.remove(fileName: snapshotFileName(profileID: profileID))
        defaults.removeObject(forKey: legacyPrefix + profileID.uuidString)
    }

    private func snapshotFileName(profileID: UUID) -> String {
        "wallet-snapshot-\(profileID.uuidString.lowercased()).json"
    }
}

@MainActor
final class TransactionGraphCache {
    private struct DiskCache: Codable, Sendable {
        let schemaVersion: Int
        let graphs: [String: TransactionGraphDetails]
        let lastRefreshedAt: [String: Date]?
    }

    static let shared = TransactionGraphCache()

    private let storage: ProtectedWalletStorage
    private let persistenceQueue = DispatchQueue(
        label: "org.kassigner.transactionGraphCache.persistence",
        qos: .utility
    )
    private var loadedProfiles = Set<UUID>()
    private var loadingProfiles: [UUID: Task<DiskCache?, Never>] = [:]
    private var profileGenerations: [UUID: UInt64] = [:]
    private var graphsByProfile: [UUID: [String: TransactionGraphDetails]] = [:]
    private var refreshDatesByProfile: [UUID: [String: Date]] = [:]
    private var dirtyProfiles = Set<UUID>()
    private var persistenceVersions: [UUID: UInt64] = [:]

    init(storage: ProtectedWalletStorage = .shared) {
        self.storage = storage
    }

    func graph(profileID: UUID, transactionID: String) async -> TransactionGraphDetails? {
        await loadIfNeeded(profileID: profileID)
        return graphsByProfile[profileID]?[normalizedID(transactionID)]
    }

    func shouldRefresh(_ graph: TransactionGraphDetails, profileID: UUID) -> Bool {
        guard graph.hasUnresolvedDetails else { return false }
        guard let lastRefresh = refreshDatesByProfile[profileID]?[normalizedID(graph.transactionID)] else {
            return true
        }
        let elapsed = Date().timeIntervalSince(lastRefresh)
        return elapsed < 0 || elapsed >= 15 * 60
    }

    func save(
        _ graphs: [TransactionGraphDetails],
        profileID: UUID,
        markRefreshed: Bool = false
    ) async {
        guard !graphs.isEmpty else { return }
        let generation = profileGenerations[profileID, default: 0]
        await loadIfNeeded(profileID: profileID)
        guard profileGenerations[profileID, default: 0] == generation else { return }

        var refreshDates = refreshDatesByProfile[profileID, default: [:]]
        var changed = false
        for graph in graphs {
            let id = normalizedID(graph.transactionID)
            if let existing = graphsByProfile[profileID]?[id],
               !existing.hasUnresolvedDetails,
               graph.hasUnresolvedDetails {
                continue
            }
            if graphsByProfile[profileID]?[id] != graph {
                graphsByProfile[profileID, default: [:]][id] = graph
                refreshDates.removeValue(forKey: id)
                changed = true
            }
            if graph.hasUnresolvedDetails, markRefreshed {
                refreshDates[id] = Date()
                changed = true
            } else if !graph.hasUnresolvedDetails,
                      refreshDates.removeValue(forKey: id) != nil {
                changed = true
            }
        }
        guard changed || dirtyProfiles.contains(profileID) else { return }
        refreshDatesByProfile[profileID] = refreshDates
        dirtyProfiles.insert(profileID)
        persistenceVersions[profileID, default: 0] &+= 1
        let version = persistenceVersions[profileID, default: 0]
        let saved = await persist(
            graphsByProfile[profileID, default: [:]],
            refreshDates: refreshDates,
            profileID: profileID
        )
        if saved,
           profileGenerations[profileID, default: 0] == generation,
           persistenceVersions[profileID] == version {
            dirtyProfiles.remove(profileID)
        }
    }

    func remove(profileID: UUID) {
        profileGenerations[profileID, default: 0] &+= 1
        loadedProfiles.remove(profileID)
        loadingProfiles.removeValue(forKey: profileID)
        graphsByProfile.removeValue(forKey: profileID)
        refreshDatesByProfile.removeValue(forKey: profileID)
        dirtyProfiles.remove(profileID)
        persistenceVersions.removeValue(forKey: profileID)
        let name = fileName(profileID: profileID)
        let directoryURL = storage.directoryURL
        persistenceQueue.sync {
            ProtectedWalletStorage(directoryURL: directoryURL).remove(fileName: name)
        }
    }

    private func loadIfNeeded(profileID: UUID) async {
        guard !loadedProfiles.contains(profileID) else { return }
        let generation = profileGenerations[profileID, default: 0]
        let task: Task<DiskCache?, Never>
        if let existing = loadingProfiles[profileID] {
            task = existing
        } else {
            let name = fileName(profileID: profileID)
            let directoryURL = storage.directoryURL
            let queue = persistenceQueue
            task = Task {
                await withCheckedContinuation { continuation in
                    queue.async {
                        let diskStorage = ProtectedWalletStorage(directoryURL: directoryURL)
                        continuation.resume(returning: diskStorage.load(DiskCache.self, fileName: name))
                    }
                }
            }
            loadingProfiles[profileID] = task
        }
        let cache = await task.value
        guard profileGenerations[profileID, default: 0] == generation,
              loadedProfiles.insert(profileID).inserted else { return }
        loadingProfiles.removeValue(forKey: profileID)
        guard cache?.schemaVersion == 1 else { return }
        graphsByProfile[profileID] = cache?.graphs ?? [:]
        refreshDatesByProfile[profileID] = cache?.lastRefreshedAt ?? [:]
    }

    private func persist(
        _ graphs: [String: TransactionGraphDetails],
        refreshDates: [String: Date],
        profileID: UUID
    ) async -> Bool {
        let cache = DiskCache(
            schemaVersion: 1,
            graphs: graphs,
            lastRefreshedAt: refreshDates
        )
        let name = fileName(profileID: profileID)
        let directoryURL = storage.directoryURL
        return await withCheckedContinuation { continuation in
            persistenceQueue.async {
                let diskStorage = ProtectedWalletStorage(directoryURL: directoryURL)
                continuation.resume(returning: diskStorage.save(cache, fileName: name))
            }
        }
    }

    private func normalizedID(_ transactionID: String) -> String {
        transactionID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func fileName(profileID: UUID) -> String {
        "transaction-graphs-\(profileID.uuidString.lowercased()).json"
    }
}

@MainActor
final class WalletSyncService: ObservableObject {
    static let cachedVirtualBlueScoreKey = "kassigner.mainnetVirtualBlueScore.v1"
    static let cachedTestnetVirtualBlueScoreKey = "kassigner.testnet10VirtualBlueScore.v1"

    enum AddressDiscoveryPolicy {
        case lightweight
        case comprehensive
    }

    struct DiscoveryPlan: Equatable {
        let receiveCount: Int
        let changeCount: Int
        let nextReceiveIndex: Int
        let nextChangeIndex: Int
        let reachedSafetyLimit: Bool
    }

    struct DiscoveryProgress: Equatable {
        let title: String
        let detail: String
        let fraction: Double
    }

    struct TransactionHistoryProgress: Equatable {
        enum Phase: Equatable {
            case locatingAddresses
            case loadingAddresses
            case waitingForIndexer
            case retryingThrottledAddresses
            case finalizing
        }

        let profileID: UUID
        let completedAddresses: Int
        let totalAddresses: Int
        let phase: Phase

        var fraction: Double? {
            if phase == .finalizing { return 0.99 }
            guard totalAddresses > 0 else { return nil }
            return min(1, max(0, Double(completedAddresses) / Double(totalAddresses)))
        }

        var detail: String {
            switch phase {
            case .locatingAddresses:
                return "Finding active wallet addresses…"
            case .loadingAddresses:
                guard totalAddresses > 0 else {
                    return "Finding active wallet addresses…"
                }
                return "Loading address \(completedAddresses) of \(totalAddresses)…"
            case .waitingForIndexer:
                return "Kaspa's history indexer is slow. Waiting on remaining addresses…"
            case .retryingThrottledAddresses:
                return "Kaspa is busy. Retrying remaining addresses…"
            case .finalizing:
                return "Finalizing transaction history…"
            }
        }
    }

    private struct InitialDiscoveryCheckpoint {
        let profile: WalletProfile
    }

    enum RefreshReason: Hashable {
        case manual, activation, liveNotification, scheduled, connectivityRestored
        case postBroadcast, importRetry, nodeSettingsChanged, transactionValidation, feeEstimate
        case historicalDiscovery, historyScreen

        // Force bypasses a cooldown. Freshness independently decides whether
        // work that started before this request can satisfy it.
        var needsFreshPass: Bool {
            switch self {
            case .activation, .scheduled, .historyScreen: false
            default: true
            }
        }
    }

    enum RefreshWork: Hashable {
        // Wallet work retains the existing node balance, UTXO, fee, and address
        // synchronization. Discovery policy controls its address coverage.
        case wallet, transactionHistory, confirmationScore, historicalAddresses
    }

    struct RefreshRequest {
        let reason: RefreshReason
        var work: Set<RefreshWork> = [.wallet, .transactionHistory]
        var force = true
        var retryInitialDiscoveryWhenOffline = false
        var minimumInterval: TimeInterval = 9
        var forceTransactionHistory = false
        var keepTransactionProgressThroughReconciliation = false
        var addressDiscoveryPolicy: AddressDiscoveryPolicy = .lightweight
    }

    struct ActivationRefreshPolicy {
        private var lastContext: RefreshContext?

        mutating func request(profile: WalletProfile, context: RefreshContext) -> RefreshRequest {
            let needsFreshHistory = lastContext != context
            lastContext = context
            return RefreshRequest(reason: .activation, force: false,
                forceTransactionHistory: needsFreshHistory,
                keepTransactionProgressThroughReconciliation: profile.requiresInitialDiscovery || profile.requiresInitialHistorySync,
                addressDiscoveryPolicy: profile.requiresInitialDiscovery ? .comprehensive : .lightweight)
        }
    }

    enum RefreshOutcome: Equatable {
        case completed
        case unchanged
        case scheduled
        case failed(String)
        case obsolete
        case notRequested
    }

    struct RefreshResult {
        let request: RefreshRequest
        let context: RefreshContext?
        fileprivate(set) var walletSnapshot: WalletSyncPayload?
        private(set) var outcomes: [RefreshWork: RefreshOutcome] = [:]

        subscript(_ work: RefreshWork) -> RefreshOutcome {
            get { outcomes[work] ?? .notRequested }
            set { outcomes[work] = newValue }
        }
    }

    private struct WalletRefreshExecution {
        var wallet: RefreshOutcome = .obsolete
        var history: RefreshOutcome = .obsolete
        var snapshot: WalletSyncPayload?
    }

    @MainActor
    private final class RefreshWaiter<Value> {
        private var result: Value?
        private var continuation: CheckedContinuation<Value, Never>?
        private let obsolete: Value
        private var onWalletReady: (() -> Void)?

        init(obsolete: Value, onWalletReady: (() -> Void)? = nil) {
            self.obsolete = obsolete
            self.onWalletReady = onWalletReady
        }

        func walletReady() {
            guard result == nil else { return }
            let callback = onWalletReady
            onWalletReady = nil
            callback?()
        }

        func finish(_ value: Value) {
            guard result == nil else { return }
            result = value
            onWalletReady = nil
            continuation?.resume(returning: value)
            continuation = nil
        }

        func cancel() { finish(obsolete) }

        func value() async -> Value {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        finish(obsolete)
                        continuation.resume(returning: obsolete)
                    } else if let result {
                        continuation.resume(returning: result)
                    } else {
                        self.continuation = continuation
                    }
                }
            } onCancel: {
                // Cancel only this caller; other callers still own shared work.
                Task { @MainActor in self.cancel() }
            }
        }
    }

    @MainActor
    private final class RefreshRun<Request> {
        let profileID: UUID
        let generation: UInt64
        var request: Request
        var hasStarted = false
        var walletIsReady = false
        var task: Task<Void, Never>?

        init(profileID: UUID, generation: UInt64, request: Request) {
            self.profileID = profileID
            self.generation = generation
            self.request = request
        }
    }

    private struct QueuedRefreshRequest {
        var profile: WalletProfile
        var walletStore: WalletStore
        var engine: KasSignerEngine
        var preferences: AppPreferences
        var force: Bool
        var retryInitialDiscoveryWhenOffline: Bool
        var minimumInterval: TimeInterval
        var includeTransactionHistory: Bool
        var forceTransactionHistory: Bool
        var keepTransactionProgressThroughReconciliation: Bool
        var addressDiscoveryPolicy: AddressDiscoveryPolicy
        let node: NodeContext
        var reasons: Set<RefreshReason>
        var completions: [RefreshWaiter<WalletRefreshExecution>]

        func covers(_ other: QueuedRefreshRequest) -> Bool {
            node == other.node
                && (!other.includeTransactionHistory || includeTransactionHistory)
                && (!other.forceTransactionHistory || forceTransactionHistory)
                && (!other.keepTransactionProgressThroughReconciliation || keepTransactionProgressThroughReconciliation)
                && (!other.retryInitialDiscoveryWhenOffline || retryInitialDiscoveryWhenOffline)
                && (other.addressDiscoveryPolicy == .lightweight || addressDiscoveryPolicy == .comprehensive)
                && Set(profile.receiveAddresses).isSuperset(of: other.profile.receiveAddresses)
                && Set(profile.changeAddresses).isSuperset(of: other.profile.changeAddresses)
                && profile.nextReceiveIndex >= other.profile.nextReceiveIndex
                && profile.nextChangeIndex >= other.profile.nextChangeIndex
        }

        mutating func merge(_ other: QueuedRefreshRequest) {
            profile = other.profile
            preferences = other.preferences
            force = force || other.force
            retryInitialDiscoveryWhenOffline = retryInitialDiscoveryWhenOffline || other.retryInitialDiscoveryWhenOffline
            minimumInterval = min(minimumInterval, other.minimumInterval)
            includeTransactionHistory = includeTransactionHistory || other.includeTransactionHistory
            forceTransactionHistory = forceTransactionHistory || other.forceTransactionHistory
            keepTransactionProgressThroughReconciliation =
                keepTransactionProgressThroughReconciliation
                || other.keepTransactionProgressThroughReconciliation
            if other.addressDiscoveryPolicy == .comprehensive {
                addressDiscoveryPolicy = .comprehensive
            }
            reasons.formUnion(other.reasons)
            completions.append(contentsOf: other.completions)
        }
    }

    private struct HistoryRefreshRequest {
        var profile: WalletProfile
        var walletStore: WalletStore
        var force: Bool
        var keepProgressVisible: Bool
        var needsFreshPass: Bool
        var completions: [RefreshWaiter<RefreshOutcome>]

        func covers(_ other: HistoryRefreshRequest) -> Bool {
            (!other.keepProgressVisible || keepProgressVisible)
                && Set(profile.receiveAddresses + profile.changeAddresses)
                    .isSuperset(of: other.profile.receiveAddresses + other.profile.changeAddresses)
        }

        mutating func merge(_ other: HistoryRefreshRequest) {
            // History needs address membership, not derivation order. A later
            // caller holding an older profile must not shrink pending coverage.
            let receive = profile.receiveAddresses
            let change = profile.changeAddresses
            profile = other.profile
            let knownReceive = Set(profile.receiveAddresses)
            let knownChange = Set(profile.changeAddresses)
            profile.receiveAddresses += receive.filter { !knownReceive.contains($0) }
            profile.changeAddresses += change.filter { !knownChange.contains($0) }
            force = force || other.force
            keepProgressVisible = keepProgressVisible || other.keepProgressVisible
            needsFreshPass = needsFreshPass || other.needsFreshPass
            completions.append(contentsOf: other.completions)
        }
    }

    enum State: Equatable {
        case idle
        case syncing
        case connected
        case failed(String)

        var title: String {
            switch self {
            case .idle: "Ready"
            case .syncing: "Connecting..."
            case .connected: "Connected"
            case .failed: "No connection"
            }
        }
    }

    struct NodeContext: Equatable {
        let network: KaspaNetwork
        let mode: NodeConnectionMode
        let customURL: String

        @MainActor init(_ preferences: AppPreferences) {
            network = preferences.network
            mode = preferences.activeNodeMode
            customURL = preferences.activeCustomNodeURL
        }
    }

    struct RefreshContext: Equatable {
        let profileID: UUID
        let generation: UInt64
        let node: NodeContext
    }

    func refreshContext(profile: WalletProfile, preferences: AppPreferences) -> RefreshContext? {
        guard activeProfileID == profile.id, profile.network.lowercased() == preferences.network.rawValue else { return nil }
        return RefreshContext(profileID: profile.id, generation: activeProfileGeneration, node: NodeContext(preferences))
    }

    func isCurrent(_ context: RefreshContext, walletStore: WalletStore, preferences: AppPreferences) -> Bool {
        !Task.isCancelled && activeProfileID == context.profileID
            && activeProfileGeneration == context.generation
            && walletStore.selectedProfileID == context.profileID
            && activeNetwork == context.node.network
            && NodeContext(preferences) == context.node
    }

    private func isReconciliationCurrent(_ profileID: UUID, generation: UInt64, walletStore: WalletStore) -> Bool {
        !Task.isCancelled && activeProfileID == profileID && activeProfileGeneration == generation
            && walletStore.selectedProfileID == profileID
            && walletStore.profiles.contains(where: { $0.id == profileID })
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var snapshot: WalletSyncPayload?
    @Published private(set) var feeEstimate: FeeEstimate?
    @Published private(set) var isNetworkAvailable = true
    @Published private(set) var isRefreshingTransactionHistory = false
    @Published private(set) var transactionHistoryProgress: TransactionHistoryProgress?
    @Published private(set) var transactionHistoryError: String?
    @Published private(set) var transactionHistoryUpdatedAt: Date?
    @Published private(set) var virtualBlueScore: UInt64?
    @Published private(set) var initialDiscoveryProgress: DiscoveryProgress?
    @Published private(set) var initialDiscoveryError: String?
    @Published private(set) var discoveryNotice: String?
    @Published private(set) var historicalDiscoveryError: String?
    @Published private(set) var isCheckingHistoricalAddresses = false
    private var initialDiscoveryStage = "Preparing wallet discovery"
    private var initialDiscoveryCheckpoint: InitialDiscoveryCheckpoint?

    var snapshotProfileID: UUID? { snapshot == nil ? nil : activeProfileID }
    private var activeProfileID: UUID?
    @Published private(set) var activeProfileGeneration: UInt64 = 0
    private var lastRefreshAttempt: Date?
    private struct HistoryAttempt {
        let id = UUID()
        let generation: UInt64
        let startedAt = Date()
    }
    private var lastTransactionHistoryAttempt: [UUID: HistoryAttempt] = [:]
    private var transactionHistoryProfilesInFlight: [UUID: UInt64] = [:]
    private var initialHistoryReadyToRevealProfileID: UUID?
    private var pendingInitialHistoryPersistence: (
        profileID: UUID,
        generation: UInt64,
        history: TransactionHistorySyncResult
    )?
    private var transactionProgressStallTask: Task<Void, Never>?
    private var initialHistoryRun: (
        id: UUID,
        profileID: UUID,
        generation: UInt64,
        task: Task<Void, Never>
    )?
    private var refreshRun: RefreshRun<QueuedRefreshRequest>?
    private var queuedRefresh: QueuedRefreshRequest?
    private var historyRefreshRun: RefreshRun<HistoryRefreshRequest>?
    private var queuedHistoryRefresh: HistoryRefreshRequest?
    private var pendingHistoryReconciliation: (profileID: UUID, generation: UInt64, allowInitialReveal: Bool)?
    private var historicalDiscoveryRun: (
        profileID: UUID,
        generation: UInt64,
        task: Task<Void, Never>
    )?
    private var lastHistoricalDiscoveryAttempt: [UUID: Date] = [:]
    private var virtualBlueScoreRefreshID: UUID?
    private var tangemHistoricalRetryAfter: [UUID: Date] = [:]
    private var lastVirtualBlueScoreAttempt: Date?
    private var latestObservedVirtualBlueScore: UInt64?
    private var activeNetwork: KaspaNetwork = .mainnet
    private var lastVirtualBlueScorePersistenceAt: Date?
    private let transactionHistoryClient: TransactionHistoryClient
    private let defaults: UserDefaults
    private let outgoingReconciliationKeyPrefix =
        "kassigner.outgoingReconciliation.v1."
    private let networkAvailability: (() -> Bool)?
    private let walletSyncOverride: ((WalletProfile, [String: Any]) async throws -> WalletSyncPayload)?
    private let feeEstimateOverride: (([String: Any]) async throws -> FeeEstimate)?
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "org.kassigner.KasSigner.network-monitor")

    func preload(profile: WalletProfile?, invalidateCurrent: Bool = false) {
        guard invalidateCurrent || activeProfileID != profile?.id || (profile == nil && snapshot != nil) else { return }

        if initialDiscoveryCheckpoint?.profile.id != profile?.id {
            initialDiscoveryCheckpoint = nil
        }
        activeProfileGeneration &+= 1
        virtualBlueScoreRefreshID = nil
        confirmationResolutionInFlight.removeAll()
        cancelRefreshRequests()
        historicalDiscoveryRun?.task.cancel()
        historicalDiscoveryRun = nil
        isCheckingHistoricalAddresses = false
        historicalDiscoveryError = nil
        initialHistoryRun?.task.cancel()
        initialHistoryRun = nil
        transactionProgressStallTask?.cancel()
        transactionProgressStallTask = nil
        transactionHistoryProfilesInFlight.removeAll()
        isRefreshingTransactionHistory = false
        transactionHistoryProgress = nil
        activeProfileID = profile?.id
        activeNetwork = profile?.network == KaspaNetwork.testnet10.rawValue ? .testnet10 : .mainnet
        let scoreCacheKey = activeNetwork == .testnet10
            ? Self.cachedTestnetVirtualBlueScoreKey : Self.cachedVirtualBlueScoreKey
        virtualBlueScore = defaults.string(forKey: scoreCacheKey).flatMap(UInt64.init)
        latestObservedVirtualBlueScore = nil
        lastRefreshAttempt = nil
        transactionHistoryError = nil
        transactionHistoryUpdatedAt = nil
        initialDiscoveryProgress = nil
        initialDiscoveryError = nil
        discoveryNotice = nil
        initialHistoryReadyToRevealProfileID = nil
        pendingInitialHistoryPersistence = nil
        lastVirtualBlueScoreAttempt = nil
        state = isNetworkAvailable ? .idle : .failed("No internet connection.")

        snapshot = profile.flatMap { WalletSnapshotCache.shared.load(profileID: $0.id) }
    }

    func clearDiscoveryNotice() {
        discoveryNotice = nil
    }

    func checkHistoricalAddressesIfNeeded(
        profile: WalletProfile,
        walletStore: WalletStore,
        engine: KasSignerEngine,
        preferences: AppPreferences,
        force: Bool = false
    ) async {
        guard activeProfileID == profile.id,
              !profile.requiresInitialDiscovery,
              !profile.requiresInitialHistorySync else { return }
        let generation = activeProfileGeneration
        if let run = historicalDiscoveryRun,
           run.profileID == profile.id,
           run.generation == generation {
            await run.task.value
            return
        }

        let latest = walletStore.profiles.first(where: { $0.id == profile.id }) ?? profile
        let now = Date()
        if !force, profile.isTangemWallet,
           let retryAfter = tangemHistoricalRetryAfter[profile.id], now < retryAfter { return }
        if !force,
           let lastCheck = latest.lastHistoricalDiscoveryAt,
           now.timeIntervalSince(lastCheck) < 5 * 60 {
            return
        }
        if !force,
           let lastAttempt = lastHistoricalDiscoveryAttempt[profile.id],
           now.timeIntervalSince(lastAttempt) < 60 {
            return
        }
        guard isNetworkAvailable else {
            return
        }
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else { return }
        guard latest.receiveAddresses.count <= 512, latest.changeAddresses.count <= 512 else {
            historicalDiscoveryError = TransactionHistoryError.discoveryRangeExceeded.localizedDescription
            return
        }
        guard preferences.activeNodeMode == .automatic else {
            historicalDiscoveryError = "Historical address coverage needs Automatic Nodes. Current UTXOs can still refresh."
            return
        }

        lastHistoricalDiscoveryAttempt[profile.id] = now
        historicalDiscoveryError = nil
        isCheckingHistoricalAddresses = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeProfileID == profile.id,
                   self.activeProfileGeneration == generation {
                    self.isCheckingHistoricalAddresses = false
                    self.historicalDiscoveryRun = nil
                }
            }
            do {
                let maximumAddressesPerChain = 512
                let candidates = try await engine.extendAddresses(
                    for: latest,
                    receiveCount: max(0, maximumAddressesPerChain - latest.receiveAddresses.count),
                    changeCount: max(0, maximumAddressesPerChain - latest.changeAddresses.count)
                )
                try Task.checkCancellation()
                let active = try await self.transactionHistoryClient.activeAddresses(
                    in: candidates.receiveAddresses + candidates.changeAddresses, network: network,
                    batchSize: profile.isTangemWallet ? 50 : 250
                )
                try Task.checkCancellation()
                guard self.activeProfileID == profile.id,
                      self.activeProfileGeneration == generation,
                      let current = walletStore.profiles.first(where: { $0.id == profile.id })
                else { return }

                let plan = Self.discoveryPlan(
                    receiveAddresses: candidates.receiveAddresses,
                    changeAddresses: candidates.changeAddresses,
                    activeAddresses: active,
                    currentNextReceiveIndex: current.nextReceiveIndex,
                    currentNextChangeIndex: current.nextChangeIndex
                )
                var discovered = current
                discovered.receiveAddresses = Array(candidates.receiveAddresses.prefix(plan.receiveCount))
                discovered.changeAddresses = Array(candidates.changeAddresses.prefix(plan.changeCount))
                discovered.nextReceiveIndex = plan.nextReceiveIndex
                discovered.nextChangeIndex = plan.nextChangeIndex
                discovered.lastHistoricalDiscoveryAt = Date()
                self.tangemHistoricalRetryAfter.removeValue(forKey: profile.id)
                let normalizedActive = Set(active.map { $0.lowercased() })
                discovered.earliestFreshReceiveIndex = discovered.receiveAddresses.firstIndex {
                    !normalizedActive.contains($0.lowercased())
                }
                let addressesChanged = discovered.receiveAddresses != current.receiveAddresses
                    || discovered.changeAddresses != current.changeAddresses
                    || discovered.nextReceiveIndex != current.nextReceiveIndex
                    || discovered.nextChangeIndex != current.nextChangeIndex
                let didPersist = walletStore.update(discovered)
                if !didPersist {
                    // A failed write must not make this session believe the
                    // historical check will survive an app restart.
                    discovered.lastHistoricalDiscoveryAt = current.lastHistoricalDiscoveryAt
                    _ = walletStore.update(discovered)
                    self.historicalDiscoveryError = "The updated address range could not be saved. Check device storage, then retry the address check."
                }
                if addressesChanged {
                    await self.refresh(
                        RefreshRequest(reason: .historicalDiscovery, forceTransactionHistory: true),
                        profile: discovered,
                        walletStore: walletStore,
                        engine: engine,
                        preferences: preferences
                    )
                    guard !Task.isCancelled, self.activeProfileID == profile.id,
                          self.activeProfileGeneration == generation else { return }
                    if case .failed = self.state {
                        self.historicalDiscoveryError = "New addresses were found, but current UTXOs could not be refreshed. Reconnect and try again."
                    }
                }
            } catch is CancellationError {
                self.lastHistoricalDiscoveryAttempt.removeValue(forKey: profile.id)
            } catch {
                guard self.activeProfileID == profile.id,
                      self.activeProfileGeneration == generation else { return }
                if profile.isTangemWallet {
                    // Back off from completion, so a slow failed request cannot immediately restart.
                    self.tangemHistoricalRetryAfter[profile.id] = Date().addingTimeInterval(5 * 60)
                }
                self.historicalDiscoveryError = "Historical address coverage could not be checked. Cached addresses and current UTXOs remain available. Pull to refresh to retry."
            }
        }
        historicalDiscoveryRun = (profile.id, generation, task)
        await task.value
    }

    @discardableResult
    func refreshVirtualBlueScore(force: Bool = false) async -> RefreshOutcome {
        guard !Task.isCancelled else { return .obsolete }
        guard isNetworkAvailable else { return .failed("No internet connection.") }
        if virtualBlueScoreRefreshID != nil { return .scheduled }
        if !force, let lastVirtualBlueScoreAttempt,
           Date().timeIntervalSince(lastVirtualBlueScoreAttempt) < 0.20 { return .unchanged }
        let runID = UUID()
        let generation = activeProfileGeneration
        let requestedProfile = activeProfileID
        let requestedNetwork = activeNetwork
        lastVirtualBlueScoreAttempt = Date()
        virtualBlueScoreRefreshID = runID
        defer {
            if virtualBlueScoreRefreshID == runID { virtualBlueScoreRefreshID = nil }
        }
        do {
            let fetchedScore = try await transactionHistoryClient.virtualBlueScore(network: requestedNetwork)
            guard !Task.isCancelled, activeProfileGeneration == generation,
                  activeProfileID == requestedProfile, activeNetwork == requestedNetwork else { return .obsolete }
            rememberVirtualBlueScore(fetchedScore)
            return .completed
        } catch {
            // Keep the last node-driven score when a transient request fails.
            guard !Task.isCancelled, activeProfileGeneration == generation,
                  activeProfileID == requestedProfile, activeNetwork == requestedNetwork else { return .obsolete }
            return .failed(error.localizedDescription)
        }
    }

    func rememberVirtualBlueScore(_ score: UInt64) {
        guard score > (virtualBlueScore ?? 0) else { return }
        virtualBlueScore = score
        let cacheKey = activeNetwork == .testnet10
            ? Self.cachedTestnetVirtualBlueScoreKey : Self.cachedVirtualBlueScoreKey
        defaults.set(String(score), forKey: cacheKey)
    }

    func observeVirtualBlueScore(_ score: UInt64) {
        guard score > (latestObservedVirtualBlueScore ?? virtualBlueScore ?? 0) else { return }
        latestObservedVirtualBlueScore = score
        let now = Date()
        if lastVirtualBlueScorePersistenceAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
            persistObservedVirtualBlueScore()
        }
    }

    func persistObservedVirtualBlueScore() {
        guard let score = latestObservedVirtualBlueScore else { return }
        rememberVirtualBlueScore(score)
        lastVirtualBlueScorePersistenceAt = Date()
    }

    func transactionGraph(
        transactionID: String,
        profile: WalletProfile
    ) async throws -> TransactionGraphDetails {
        let cachedGraph = await TransactionGraphCache.shared.graph(
            profileID: profile.id,
            transactionID: transactionID
        )
        if let cachedGraph,
           !TransactionGraphCache.shared.shouldRefresh(cachedGraph, profileID: profile.id) {
            return cachedGraph
        }
        guard isNetworkAvailable else {
            if let cachedGraph { return cachedGraph }
            throw URLError(.notConnectedToInternet)
        }
        do {
            guard let graph = try await transactionHistoryClient.transactionGraph(
                id: transactionID,
                for: profile
            ) else {
                throw TransactionHistoryError.invalidResponse
            }
            await TransactionGraphCache.shared.save(
                [graph],
                profileID: profile.id,
                markRefreshed: true
            )
            return graph
        } catch {
            if let cachedGraph { return cachedGraph }
            throw error
        }
    }

    init(defaults: UserDefaults = .standard, networkAvailability: (() -> Bool)? = nil,
         historyClient: TransactionHistoryClient = TransactionHistoryClient(),
         walletSync: ((WalletProfile, [String: Any]) async throws -> WalletSyncPayload)? = nil,
         feeEstimate: (([String: Any]) async throws -> FeeEstimate)? = nil) {
        self.defaults = defaults
        self.walletSyncOverride = walletSync
        self.feeEstimateOverride = feeEstimate
        self.networkAvailability = networkAvailability
        self.transactionHistoryClient = historyClient
        virtualBlueScore = defaults.string(forKey: Self.cachedVirtualBlueScoreKey)
            .flatMap(UInt64.init)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasAvailable = self.isNetworkAvailable
                self.isNetworkAvailable = path.status == .satisfied
                if path.status != .satisfied {
                    self.state = .failed("No internet connection.")
                } else if !wasAvailable {
                    self.state = .idle
                }
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    /// The shared entry point for wallet refresh triggers. Scheduling, throttles,
    /// and background-history behavior remain owned by the existing workers.
    @discardableResult
    func refresh(
        _ request: RefreshRequest,
        profile: WalletProfile,
        walletStore: WalletStore,
        engine: KasSignerEngine,
        preferences: AppPreferences,
        onWalletReady: (() -> Void)? = nil
    ) async -> RefreshResult {
        guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
              profile.network.lowercased() == preferences.network.rawValue else {
            var result = RefreshResult(request: request, context: nil)
            for work in request.work { result[work] = .obsolete }
            return result
        }
        if activeProfileID != profile.id {
            preload(profile: profile)
        } else if let run = refreshRun, run.request.node != NodeContext(preferences) {
            preload(profile: profile, invalidateCurrent: true)
        }
        guard let context = refreshContext(profile: profile, preferences: preferences) else {
            var result = RefreshResult(request: request, context: nil)
            for work in request.work { result[work] = .obsolete }
            return result
        }
        var result = RefreshResult(request: request, context: context)
        let includesHistory = request.work.contains(.transactionHistory)
        if request.work.contains(.wallet) {
            let execution = await refreshWallet(
                reason: request.reason,
                profile: profile, walletStore: walletStore, engine: engine, preferences: preferences,
                force: request.force,
                retryInitialDiscoveryWhenOffline: request.retryInitialDiscoveryWhenOffline,
                minimumInterval: request.minimumInterval,
                includeTransactionHistory: includesHistory,
                forceTransactionHistory: request.forceTransactionHistory,
                keepTransactionProgressThroughReconciliation: request.keepTransactionProgressThroughReconciliation,
                addressDiscoveryPolicy: request.addressDiscoveryPolicy,
                onWalletReady: onWalletReady
            )
            result[.wallet] = execution.wallet
            result.walletSnapshot = execution.snapshot
            if includesHistory {
                result[.transactionHistory] = execution.history
            }
        } else if includesHistory {
            result[.transactionHistory] = await refreshTransactionHistory(profile: profile, walletStore: walletStore,
                force: request.forceTransactionHistory,
                keepProgressVisible: request.keepTransactionProgressThroughReconciliation,
                needsFreshPass: request.reason.needsFreshPass)
        }
        if isCurrent(context, walletStore: walletStore, preferences: preferences),
           request.work.contains(.historicalAddresses) {
            let previousAttempt = lastHistoricalDiscoveryAttempt[profile.id]
            let joinedRun = historicalDiscoveryRun != nil
            await checkHistoricalAddressesIfNeeded(profile: profile, walletStore: walletStore,
                engine: engine, preferences: preferences, force: request.force)
            if let error = historicalDiscoveryError {
                result[.historicalAddresses] = .failed(error)
            } else {
                result[.historicalAddresses] = joinedRun || lastHistoricalDiscoveryAttempt[profile.id] != previousAttempt
                    ? .completed : .unchanged
            }
        }
        if isCurrent(context, walletStore: walletStore, preferences: preferences),
           request.work.contains(.confirmationScore) {
            result[.confirmationScore] = await refreshVirtualBlueScore(force: request.force)
        }
        if !isCurrent(context, walletStore: walletStore, preferences: preferences) {
            for work in request.work { result[work] = .obsolete }
        }
        return result
    }

    func completedWalletSnapshot(
        from result: RefreshResult,
        walletStore: WalletStore,
        preferences: AppPreferences
    ) -> WalletSyncPayload? {
        guard let context = result.context,
              isCurrent(context, walletStore: walletStore, preferences: preferences),
              result[.wallet] == .completed || result[.wallet] == .unchanged else { return nil }
        return result.walletSnapshot
    }

    private func refreshWallet(
        reason: RefreshReason,
        profile: WalletProfile,
        walletStore: WalletStore,
        engine: KasSignerEngine,
        preferences: AppPreferences,
        force: Bool = true,
        retryInitialDiscoveryWhenOffline: Bool = false,
        minimumInterval: TimeInterval = 9,
        includeTransactionHistory: Bool = true,
        forceTransactionHistory: Bool = false,
        keepTransactionProgressThroughReconciliation: Bool = false,
        addressDiscoveryPolicy: AddressDiscoveryPolicy = .lightweight,
        onWalletReady: (() -> Void)? = nil
    ) async -> WalletRefreshExecution {
        guard !Task.isCancelled, walletStore.selectedProfileID == profile.id else { return WalletRefreshExecution() }
        if activeProfileID != profile.id {
            preload(profile: profile)
        }
        let generation = activeProfileGeneration
        let completion = RefreshWaiter(obsolete: WalletRefreshExecution(), onWalletReady: onWalletReady)
        let request = QueuedRefreshRequest(
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences,
            force: force || reason.needsFreshPass,
            retryInitialDiscoveryWhenOffline: retryInitialDiscoveryWhenOffline,
            minimumInterval: minimumInterval,
            includeTransactionHistory: includeTransactionHistory,
            forceTransactionHistory: forceTransactionHistory,
            keepTransactionProgressThroughReconciliation: keepTransactionProgressThroughReconciliation,
            addressDiscoveryPolicy: addressDiscoveryPolicy,
            node: NodeContext(preferences),
            reasons: [reason],
            completions: [completion]
        )

        if let run = refreshRun,
           run.profileID == profile.id,
           run.generation == generation {
            if !run.hasStarted {
                run.request.merge(request)
            } else if !reason.needsFreshPass, run.request.covers(request) {
                run.request.completions.append(completion)
                if run.walletIsReady { completion.walletReady() }
            } else if queuedRefresh == nil {
                var followUp = request
                followUp.force = true
                queuedRefresh = followUp
            } else {
                queuedRefresh?.merge(request)
            }
            return await completion.value()
        }

        let run = RefreshRun(profileID: profile.id, generation: generation, request: request)
        refreshRun = run
        run.task = Task { @MainActor [weak self, weak run] in
            guard let self, let run else { return }
            while !Task.isCancelled,
                  self.refreshRun === run,
                  self.activeProfileID == profile.id,
                  self.activeProfileGeneration == generation {
                run.hasStarted = true
                let current = run.request
                let latestProfile = current.walletStore.profiles.first {
                    $0.id == profile.id
                } ?? current.profile
                let outcome = await self.performRefresh(
                    profile: latestProfile,
                    walletStore: current.walletStore,
                    engine: current.engine,
                    preferences: current.preferences,
                    force: current.force,
                    retryInitialDiscoveryWhenOffline: current.retryInitialDiscoveryWhenOffline,
                    minimumInterval: current.minimumInterval,
                    includeTransactionHistory: current.includeTransactionHistory,
                    forceTransactionHistory: current.forceTransactionHistory,
                    keepTransactionProgressThroughReconciliation:
                        current.keepTransactionProgressThroughReconciliation,
                    addressDiscoveryPolicy: current.addressDiscoveryPolicy,
                    needsFreshPass: current.reasons.contains(where: \.needsFreshPass),
                    onWalletReady: {
                        guard self.refreshRun === run else { return }
                        run.walletIsReady = true
                        run.request.completions.forEach { $0.walletReady() }
                    }
                )
                // An obsolete run must not consume its replacement's queue.
                guard !Task.isCancelled, self.activeProfileID == profile.id,
                      self.activeProfileGeneration == generation, self.refreshRun === run else { return }
                let historyOutcome: RefreshOutcome
                if !current.includeTransactionHistory {
                    historyOutcome = .notRequested
                } else if outcome == .completed || outcome == .unchanged {
                    // Initial history is awaited; established-wallet history is
                    // intentionally scheduled in the background by the worker.
                    historyOutcome = latestProfile.requiresInitialHistorySync
                        ? self.transactionHistoryError.map { .failed($0) } ?? .completed
                        : (outcome == .completed ? .scheduled : .unchanged)
                } else {
                    historyOutcome = outcome
                }
                let completedSnapshot = outcome == .completed || (outcome == .unchanged && self.state == .connected)
                    ? self.snapshot : nil
                let execution = WalletRefreshExecution(wallet: outcome, history: historyOutcome, snapshot: completedSnapshot)
                if (outcome == .completed || outcome == .unchanged), self.state == .connected {
                    run.request.completions.forEach { $0.walletReady() }
                }
                // Resolve this pass's callers before beginning a follow-up.
                run.request.completions.forEach { $0.finish(execution) }
                guard let next = self.queuedRefresh else {
                    self.refreshRun = nil
                    return
                }
                self.queuedRefresh = nil
                run.request = next
                run.hasStarted = false
                run.walletIsReady = false
                // Let requests already waiting on this actor join the pending
                // pass before it takes its freshness boundary.
                await Task.yield()
            }
        }
        return await completion.value()
    }

    func refreshAfterBroadcast(
        profileID: UUID,
        walletStore: WalletStore,
        protectedVaultStore: ProtectedVaultStore,
        engine: KasSignerEngine,
        preferences: AppPreferences
    ) async {
        guard let profile = walletStore.profiles.first(where: { $0.id == profileID }),
              walletStore.selectedProfileID == profileID,
              let context = refreshContext(profile: profile, preferences: preferences) else { return }
        await refresh(
            RefreshRequest(reason: .postBroadcast, work: [.wallet]),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        guard isCurrent(context, walletStore: walletStore, preferences: preferences) else { return }
        await reconcilePendingTransactions(
            profile: walletStore.profiles.first(where: { $0.id == profileID }) ?? profile,
            walletStore: walletStore
        )
        guard isCurrent(context, walletStore: walletStore, preferences: preferences) else { return }
        await protectedVaultStore.refreshAllOnChain(
            profileID: profileID,
            engine: engine,
            preferences: preferences,
            isCurrent: { self.isCurrent(context, walletStore: walletStore, preferences: preferences) }
        )
    }

    private func performRefresh(
        profile: WalletProfile,
        walletStore: WalletStore,
        engine: KasSignerEngine,
        preferences: AppPreferences,
        force: Bool,
        retryInitialDiscoveryWhenOffline: Bool,
        minimumInterval: TimeInterval,
        includeTransactionHistory: Bool,
        forceTransactionHistory: Bool,
        keepTransactionProgressThroughReconciliation: Bool,
        addressDiscoveryPolicy: AddressDiscoveryPolicy,
        needsFreshPass: Bool,
        onWalletReady: (() -> Void)?
    ) async -> RefreshOutcome {
        // NWPathMonitor can remain stale in Simulator. An explicit initial-import
        // retry should exercise the real connection rather than repeat this gate.
        let canAttemptConnection = (networkAvailability?() ?? isNetworkAvailable)
            || (retryInitialDiscoveryWhenOffline && profile.requiresInitialDiscovery)
        guard canAttemptConnection else {
            state = .failed("No internet connection.")
            if profile.requiresInitialDiscovery {
                initialDiscoveryProgress = nil
                initialDiscoveryError = "Connect to the internet and retry discovery. The wallet has not been opened."
            } else if profile.requiresInitialHistorySync {
                transactionHistoryError = "Connect to the internet, then retry the initial transaction sync."
            }
            return .failed("No internet connection.")
        }

        if activeProfileID != profile.id {
            preload(profile: profile)
        }
        let profileGeneration = activeProfileGeneration

        // An initial history run belongs to the wallet, not to the SwiftUI
        // activation task. Rejoin it instead of repeating wallet discovery or
        // starting a second transaction request after an activation change.
        if includeTransactionHistory, !needsFreshPass,
           !profile.requiresInitialDiscovery,
           profile.requiresInitialHistorySync,
           let run = initialHistoryRun,
           run.profileID == profile.id,
           run.generation == profileGeneration {
            await run.task.value
            return .unchanged
        }

        if !force,
           !profile.requiresInitialHistorySync,
           activeProfileID == profile.id,
           let lastRefreshAttempt,
           Date().timeIntervalSince(lastRefreshAttempt) < minimumInterval {
            return .unchanged
        }

        if snapshot == nil,
           let cached = WalletSnapshotCache.shared.load(profileID: profile.id) {
            snapshot = cached
        }

        lastRefreshAttempt = Date()
        if profile.requiresInitialDiscovery {
            initialDiscoveryError = nil
        }
        state = .syncing

        do {
            let beganWithInitialDiscovery = (
                walletStore.profiles.first(where: { $0.id == profile.id }) ?? profile
            ).requiresInitialDiscovery
            var profileToSync = walletStore.profiles.first(where: { $0.id == profile.id })
                ?? profile

            let resumableCheckpoint = initialDiscoveryCheckpoint.flatMap {
                $0.profile.id == profile.id ? $0 : nil
            }

            let shouldRunComprehensiveDiscovery = beganWithInitialDiscovery
                || addressDiscoveryPolicy == .comprehensive

            if beganWithInitialDiscovery && preferences.activeNodeMode == .custom {
                state = .failed("Complete discovery requires Automatic Nodes.")
                initialDiscoveryProgress = nil
                initialDiscoveryError = "Complete historical discovery needs the public address indexer. Cancel this import, select Automatic Nodes in Settings, then import again."
                return .failed("Complete discovery requires Automatic Nodes.")
            }

            if shouldRunComprehensiveDiscovery,
               preferences.activeNodeMode == .automatic,
               resumableCheckpoint == nil {
                do {
                    profileToSync = try await discoverWalletHistory(
                        profile: profileToSync,
                        engine: engine
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch where !beganWithInitialDiscovery {
                    discoveryNotice = "Complete historical address discovery could not be refreshed. KasSigner kept the account's previously discovered addresses and synchronized current UTXOs instead."
                    initialDiscoveryProgress = DiscoveryProgress(
                        title: "Synchronizing wallet",
                        detail: "Loading current UTXOs from the selected Kaspa node…",
                        fraction: 0.68
                    )
                    initialDiscoveryStage = "Synchronizing UTXOs"
                }
                guard activeProfileID == profile.id,
                      activeProfileGeneration == profileGeneration else { return .obsolete }
            }

            if let resumableCheckpoint {
                profileToSync = resumableCheckpoint.profile
                initialDiscoveryProgress = DiscoveryProgress(
                    title: "Synchronizing wallet",
                    detail: "Rechecking current UTXOs from the selected Kaspa node…",
                    fraction: 0.68
                )
                initialDiscoveryStage = "Synchronizing UTXOs"
            }

            let (result, discoveredProfile) = try await syncWithAddressDiscovery(
                profile: profileToSync,
                walletStore: walletStore,
                engine: engine,
                preferences: preferences
            )
            guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
                  activeProfileID == profile.id, activeProfileGeneration == profileGeneration else { return .obsolete }
            if beganWithInitialDiscovery {
                initialDiscoveryCheckpoint = InitialDiscoveryCheckpoint(
                    profile: discoveredProfile
                )
            }
            if discoveredProfile != profile {
                if !beganWithInitialDiscovery {
                    walletStore.update(discoveredProfile)
                    walletStore.setLastViewedReceiveIndex(
                        discoveredProfile.nextReceiveIndex,
                        for: discoveredProfile.id,
                        addressCount: discoveredProfile.receiveAddresses.count
                    )
                }
            }
            var completedProfile = discoveredProfile
            if beganWithInitialDiscovery {
                completedProfile.requiresInitialDiscovery = false
                if walletStore.pendingImportedProfile?.id == completedProfile.id {
                    guard walletStore.commitPendingImport(completedProfile) else {
                        throw KasSignerEngine.EngineError.javascript(
                            "The imported account could not be saved. Check device storage and retry."
                        )
                    }
                } else {
                    guard walletStore.update(completedProfile) else {
                        throw KasSignerEngine.EngineError.javascript(
                            "The updated account could not be saved. Check device storage and retry."
                        )
                    }
                }
                initialDiscoveryProgress = DiscoveryProgress(
                    title: "Wallet ready",
                    detail: "Addresses and UTXOs are synchronized.",
                    fraction: 1
                )
            }

            let shouldRefreshTransactionHistory = includeTransactionHistory
                && (!beganWithInitialDiscovery || preferences.activeNodeMode == .automatic)
            if shouldRefreshTransactionHistory,
               keepTransactionProgressThroughReconciliation {
                prepareTransactionHistoryProgress(profileID: profile.id)
            }

            // Commit the authoritative address and UTXO result before loading
            // indexer history. This opens the wallet while the Transactions
            // tab reports its own background synchronization progress.
            snapshot = result
            WalletSnapshotCache.shared.save(result, profileID: profile.id)
            state = .connected
            initialDiscoveryProgress = nil
            initialDiscoveryError = nil
            initialDiscoveryCheckpoint = nil
            onWalletReady?()

            do {
                let fetchedFee: FeeEstimate
                if let feeEstimateOverride {
                    fetchedFee = try await feeEstimateOverride(preferences.nodeConfiguration)
                } else {
                    fetchedFee = try await engine.getFeeEstimate(nodeConfiguration: preferences.nodeConfiguration)
                }
                guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
                      activeProfileID == profile.id, activeProfileGeneration == profileGeneration else { return .obsolete }
                feeEstimate = fetchedFee
            } catch {
                // Preserve the last valid estimate if a refresh temporarily fails.
            }

            guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
                  activeProfileID == profile.id, activeProfileGeneration == profileGeneration else { return .obsolete }

            if shouldRefreshTransactionHistory {
                if completedProfile.requiresInitialHistorySync {
                    await runOrJoinInitialHistory(
                        profile: completedProfile,
                        walletStore: walletStore,
                        needsFreshPass: needsFreshPass
                    )
                } else {
                    // Completed wallets keep their cached history visible.
                    // Indexer work must not hold up later node/UTXO refreshes.
                    Task { @MainActor [weak self] in
                        await self?.refreshTransactionHistory(
                            profile: completedProfile,
                            walletStore: walletStore,
                            force: forceTransactionHistory || beganWithInitialDiscovery,
                            keepProgressVisible: keepTransactionProgressThroughReconciliation,
                            needsFreshPass: needsFreshPass
                        )
                    }
                }
            }
            return .completed
        } catch {
            guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
                  activeProfileID == profile.id, activeProfileGeneration == profileGeneration else { return .obsolete }
            state = .failed(friendlyMessage(for: error, preferences: preferences))
            if profile.requiresInitialDiscovery {
                initialDiscoveryProgress = nil
                initialDiscoveryError = discoveryMessage(
                    for: error,
                    stage: initialDiscoveryStage,
                    preferences: preferences
                )
            }
            return .failed(friendlyMessage(for: error, preferences: preferences))
        }
    }

    func runOrJoinInitialHistory(
        profile: WalletProfile,
        walletStore: WalletStore,
        needsFreshPass: Bool = false
    ) async {
        guard activeProfileID == profile.id,
              profile.requiresInitialHistorySync else { return }
        let generation = activeProfileGeneration
        if let run = initialHistoryRun,
           run.profileID == profile.id,
           run.generation == generation {
            if needsFreshPass {
                await refreshTransactionHistory(profile: profile, walletStore: walletStore,
                    force: true, keepProgressVisible: true, needsFreshPass: true)
            } else {
                await run.task.value
            }
            return
        }

        let runID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshTransactionHistory(
                profile: profile,
                walletStore: walletStore,
                force: true,
                keepProgressVisible: true,
                needsFreshPass: needsFreshPass
            )
            // Only the initial-load owner waits for queued history passes: it
            // must not reveal cards before a required fresh pass has completed.
            while !Task.isCancelled, self.activeProfileID == profile.id,
                  self.activeProfileGeneration == generation,
                  let run = self.historyRefreshRun, let task = run.task {
                await task.value
            }
        }
        initialHistoryRun = (runID, profile.id, generation, task)
        await task.value
        if activeProfileID == profile.id,
           activeProfileGeneration == generation,
           initialHistoryRun?.id == runID,
           initialHistoryReadyToRevealProfileID != profile.id {
            initialHistoryRun = nil
        }
    }

    @discardableResult
    func refreshTransactionHistory(
        profile: WalletProfile,
        walletStore: WalletStore,
        force: Bool = false,
        keepProgressVisible: Bool = false,
        needsFreshPass: Bool = false
    ) async -> RefreshOutcome {
        guard !Task.isCancelled, activeProfileID == profile.id,
              walletStore.selectedProfileID == profile.id else { return .obsolete }
        let generation = activeProfileGeneration
        let completion = RefreshWaiter(obsolete: RefreshOutcome.obsolete)
        let request = HistoryRefreshRequest(
            profile: profile,
            walletStore: walletStore,
            force: force,
            keepProgressVisible: keepProgressVisible,
            needsFreshPass: needsFreshPass,
            completions: [completion]
        )

        if let run = historyRefreshRun,
           run.profileID == profile.id,
           run.generation == generation {
            if !run.hasStarted {
                run.request.merge(request)
            } else if !needsFreshPass, run.request.covers(request) {
                run.request.completions.append(completion)
            } else if queuedHistoryRefresh == nil {
                var followUp = request
                followUp.force = true
                queuedHistoryRefresh = followUp
            } else {
                queuedHistoryRefresh?.merge(request)
            }
            return await completion.value()
        }

        let run = RefreshRun(profileID: profile.id, generation: generation, request: request)
        historyRefreshRun = run
        run.task = Task { @MainActor [weak self, weak run] in
            guard let self, let run else { return }
            while !Task.isCancelled,
                  self.historyRefreshRun === run,
                  self.activeProfileID == profile.id,
                  self.activeProfileGeneration == generation {
                run.hasStarted = true
                let current = run.request
                let outcome = await self.performTransactionHistoryRefresh(
                    profile: current.profile,
                    walletStore: current.walletStore,
                    force: current.force || current.needsFreshPass,
                    keepProgressVisible: current.keepProgressVisible
                )
                guard !Task.isCancelled, self.activeProfileID == profile.id,
                      self.activeProfileGeneration == generation, self.historyRefreshRun === run else { return }
                run.request.completions.forEach { $0.finish(outcome) }
                if let queued = self.queuedHistoryRefresh,
                   self.initialHistoryReadyToRevealProfileID == profile.id,
                   !queued.needsFreshPass, current.covers(queued) {
                    queued.completions.forEach { $0.finish(outcome) }
                    self.queuedHistoryRefresh = nil
                }
                guard let next = self.queuedHistoryRefresh else {
                    self.historyRefreshRun = nil
                    if let pending = self.pendingHistoryReconciliation,
                       pending.profileID == profile.id, pending.generation == generation {
                        self.pendingHistoryReconciliation = nil
                        self.completeTransactionHistoryReconciliation(profileID: profile.id,
                            walletStore: current.walletStore, allowInitialReveal: pending.allowInitialReveal)
                    }
                    return
                }
                self.queuedHistoryRefresh = nil
                run.request = next
                run.hasStarted = false
                await Task.yield()
            }
        }
        return await completion.value()
    }

    private func performTransactionHistoryRefresh(
        profile: WalletProfile,
        walletStore: WalletStore,
        force: Bool,
        keepProgressVisible: Bool
    ) async -> RefreshOutcome {
        guard activeProfileID == profile.id else { return .obsolete }
        let profileGeneration = activeProfileGeneration
        let showProgress = keepProgressVisible || profile.requiresInitialHistorySync
        if transactionHistoryProfilesInFlight[profile.id] == profileGeneration { return .scheduled }
        if !force,
           let lastAttempt = lastTransactionHistoryAttempt[profile.id],
           Date().timeIntervalSince(lastAttempt.startedAt) < 30 {
            return .unchanged
        }

        let attempt = HistoryAttempt(generation: profileGeneration)
        lastTransactionHistoryAttempt[profile.id] = attempt
        transactionHistoryProfilesInFlight[profile.id] = profileGeneration
        if profile.requiresInitialHistorySync {
            initialHistoryReadyToRevealProfileID = nil
        }
        isRefreshingTransactionHistory = true
        if showProgress {
            transactionHistoryProgress = TransactionHistoryProgress(
                profileID: profile.id,
                completedAddresses: 0,
                totalAddresses: 0,
                phase: .locatingAddresses
            )
            scheduleTransactionProgressStall(profileID: profile.id, generation: profileGeneration)
        }
        transactionHistoryError = nil
        var committedCompleteHistory = false
        var canceledAttempt = false
        defer {
            let isCurrentProfile = activeProfileID == profile.id
                && activeProfileGeneration == profileGeneration
            if (canceledAttempt || Task.isCancelled || !isCurrentProfile),
               lastTransactionHistoryAttempt[profile.id]?.id == attempt.id {
                lastTransactionHistoryAttempt.removeValue(forKey: profile.id)
            }
            if isCurrentProfile {
                transactionProgressStallTask?.cancel()
                transactionProgressStallTask = nil
            }
            if transactionHistoryProfilesInFlight[profile.id] == profileGeneration {
                transactionHistoryProfilesInFlight.removeValue(forKey: profile.id)
            }
            if isCurrentProfile {
                isRefreshingTransactionHistory = !transactionHistoryProfilesInFlight.isEmpty
                if showProgress, committedCompleteHistory {
                    transactionHistoryProgress = TransactionHistoryProgress(
                        profileID: profile.id,
                        completedAddresses: 1,
                        totalAddresses: 1,
                        phase: .finalizing
                    )
                    isRefreshingTransactionHistory = true
                } else if !isRefreshingTransactionHistory {
                    transactionHistoryProgress = nil
                }
            }
        }

        do {
            if profile.requiresInitialHistorySync,
               let pending = pendingInitialHistoryPersistence,
               pending.profileID == profile.id,
               pending.generation == profileGeneration {
                committedCompleteHistory = await commitIndexedTransactionHistory(
                    pending.history,
                    profile: profile,
                    walletStore: walletStore
                )
                return transactionHistoryError.map { .failed($0) } ?? .completed
            }

            let history = try await transactionHistoryClient.transactions(
                for: profile
            ) { [weak self] completed, total, isRetrying in
                guard let self,
                      self.activeProfileID == profile.id,
                      self.activeProfileGeneration == profileGeneration else { return }
                if showProgress {
                    self.transactionHistoryProgress = TransactionHistoryProgress(
                        profileID: profile.id,
                        completedAddresses: completed,
                        totalAddresses: total,
                        phase: isRetrying ? .retryingThrottledAddresses : .loadingAddresses
                    )
                    self.scheduleTransactionProgressStall(
                        profileID: profile.id,
                        generation: profileGeneration
                    )
                }
            }
            guard activeProfileID == profile.id,
                  activeProfileGeneration == profileGeneration else { return .obsolete }
            committedCompleteHistory = await commitIndexedTransactionHistory(
                history,
                profile: profile,
                walletStore: walletStore
            )
            return transactionHistoryError.map { .failed($0) } ?? .completed
        } catch {
            guard activeProfileID == profile.id,
                  activeProfileGeneration == profileGeneration else { return .obsolete }
            guard !Task.isCancelled,
                  !(error is CancellationError),
                  (error as? URLError)?.code != .cancelled else {
                canceledAttempt = true
                return .obsolete
            }
            transactionHistoryError = error.localizedDescription
            return .failed(error.localizedDescription)
        }
    }

    @discardableResult
    func commitIndexedTransactionHistory(
        _ history: TransactionHistorySyncResult,
        profile: WalletProfile,
        walletStore: WalletStore
    ) async -> Bool {
        guard activeProfileID == profile.id else { return false }
        let generation = activeProfileGeneration
        guard walletStore.mergeSyncedTransactions(history.transactions, profileID: profile.id) else {
            if profile.requiresInitialHistorySync {
                pendingInitialHistoryPersistence = (profile.id, generation, history)
            }
            transactionHistoryError = "Transaction history was found but could not be saved on this device. Free up storage or unlock the device, then retry."
            return false
        }
        await TransactionGraphCache.shared.save(history.graphs, profileID: profile.id)
        guard activeProfileID == profile.id,
              activeProfileGeneration == generation else { return false }
        transactionHistoryUpdatedAt = Date()
        if profile.requiresInitialHistorySync {
            initialHistoryReadyToRevealProfileID = profile.id
        }
        pendingInitialHistoryPersistence = nil
        transactionHistoryError = nil
        return true
    }

    func retryInitialHistoryPersistenceIfNeeded(
        profile: WalletProfile,
        walletStore: WalletStore
    ) async -> Bool {
        guard activeProfileID == profile.id else { return false }
        if initialHistoryReadyToRevealProfileID == profile.id {
            completeTransactionHistoryReconciliation(
                profileID: profile.id,
                walletStore: walletStore
            )
            return true
        }
        guard let pending = pendingInitialHistoryPersistence,
              pending.profileID == profile.id,
              pending.generation == activeProfileGeneration else { return false }
        if await commitIndexedTransactionHistory(
            pending.history,
            profile: profile,
            walletStore: walletStore
        ) {
            completeTransactionHistoryReconciliation(
                profileID: profile.id,
                walletStore: walletStore
            )
        }
        return true
    }

    private func scheduleTransactionProgressStall(profileID: UUID, generation: UInt64) {
        transactionProgressStallTask?.cancel()
        transactionProgressStallTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled,
                  let self,
                  self.activeProfileID == profileID,
                  self.activeProfileGeneration == generation,
                  self.transactionHistoryProfilesInFlight[profileID] == generation,
                  let progress = self.transactionHistoryProgress,
                  progress.profileID == profileID,
                  progress.phase != .finalizing else { return }
            self.transactionHistoryProgress = TransactionHistoryProgress(
                profileID: profileID,
                completedAddresses: progress.completedAddresses,
                totalAddresses: progress.totalAddresses,
                phase: .waitingForIndexer
            )
        }
    }

    func prepareTransactionHistoryProgress(profileID: UUID) {
        guard activeProfileID == profileID else { return }
        transactionHistoryProgress = TransactionHistoryProgress(
            profileID: profileID,
            completedAddresses: 0,
            totalAddresses: 0,
            phase: .locatingAddresses
        )
        isRefreshingTransactionHistory = true
    }

    func completeTransactionHistoryReconciliation(
        profileID: UUID,
        walletStore: WalletStore,
        allowInitialReveal: Bool = true
    ) {
        guard activeProfileID == profileID else { return }
        if transactionHistoryProfilesInFlight[profileID] != nil || historyRefreshRun != nil {
            let priorAllowsReveal = pendingHistoryReconciliation.map {
                $0.profileID == profileID && $0.generation == activeProfileGeneration && $0.allowInitialReveal
            } ?? false
            pendingHistoryReconciliation = (profileID, activeProfileGeneration, allowInitialReveal || priorAllowsReveal)
            return
        }
        if !allowInitialReveal,
           initialHistoryReadyToRevealProfileID == profileID {
            return
        }
        var didRevealInitialHistory = false
        if allowInitialReveal,
           initialHistoryReadyToRevealProfileID == profileID,
           walletStore.profiles.contains(where: { $0.id == profileID && $0.requiresInitialHistorySync }) {
            guard walletStore.completeInitialHistorySync(profileID: profileID) else {
                transactionHistoryError = "Transaction history was saved, but its completion state could not be saved on this device. Free up storage or unlock the device, then retry."
                transactionHistoryProgress = nil
                isRefreshingTransactionHistory = false
                return
            }
            didRevealInitialHistory = true
            transactionHistoryError = nil
        }
        if initialHistoryReadyToRevealProfileID == profileID {
            initialHistoryReadyToRevealProfileID = nil
        }
        if didRevealInitialHistory,
           initialHistoryRun?.profileID == profileID {
            initialHistoryRun = nil
        }
        guard transactionHistoryProgress?.profileID == profileID else { return }
        transactionHistoryProgress = nil
        isRefreshingTransactionHistory = !transactionHistoryProfilesInFlight.isEmpty
    }

    private var confirmationResolutionOffsets: [UUID: Int] = [:]
    private var confirmationResolutionInFlight: [UUID: UUID] = [:]

    func reconcilePendingTransactions(
        profile: WalletProfile,
        walletStore: WalletStore
    ) async {
        guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
              confirmationResolutionInFlight[profile.id] == nil else { return }
        let pending = walletStore.pendingTransactions.filter {
            $0.profileID == profile.id && $0.requiresAcceptanceResolution
        }.sorted { $0.transactionID < $1.transactionID }
        guard !pending.isEmpty else { return }
        let runID = UUID()
        confirmationResolutionInFlight[profile.id] = runID
        defer {
            if confirmationResolutionInFlight[profile.id] == runID {
                confirmationResolutionInFlight.removeValue(forKey: profile.id)
            }
        }
        let generation = activeProfileGeneration
        let start = (confirmationResolutionOffsets[profile.id] ?? 0) % pending.count
        let batch = (0..<min(8, pending.count)).map { pending[(start + $0) % pending.count] }
        confirmationResolutionOffsets[profile.id] = (start + batch.count) % pending.count
        for transaction in batch {
            var resolved: [WalletTransaction] = []
            var invalidationBaselines: [String: WalletTransaction] = [:]
            guard !Task.isCancelled, walletStore.selectedProfileID == profile.id,
                  activeProfileGeneration == generation else { return }
            do {
                if let indexed = try await transactionHistoryClient.transaction(id: transaction.transactionID, for: profile,
                                                                               bypassCache: true) {
                    guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
                    let existing = walletStore.transactions.first {
                        $0.profileID == profile.id && $0.transactionID.lowercased() == indexed.transactionID.lowercased()
                    }
                    if indexed.reportedAcceptance == false,
                       (existing?.acceptingBlockBlueScore != nil || existing?.status == .confirmed) {
                        // Corroborate an explicit negative with a second fresh
                        // per-transaction read. Missing/error responses never revoke.
                        if let verified = try await transactionHistoryClient.transaction(id: indexed.transactionID, for: profile,
                                                                                         bypassCache: true),
                           let accepted = verified.reportedAcceptance {
                            if !accepted, let existing {
                                invalidationBaselines[indexed.transactionID.lowercased()] = existing
                            }
                            resolved.append(verified.verifyingAcceptance(accepted))
                        }
                    } else if indexed.reportedAcceptance == true {
                        resolved.append(indexed.verifyingAcceptance(true))
                    } else {
                        resolved.append(indexed)
                    }
                }
            } catch is CancellationError { return }
            catch {
                // Missing or delayed indexer data does not erase known state.
                // Fair rotation lets later transactions resolve on the next pass.
            }
            guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
            // Publish this result before a later lookup can stall the batch.
            walletStore.mergeResolvedTransactions(resolved, profileID: profile.id,
                                                 acceptanceInvalidationBaselines: invalidationBaselines)
        }
    }

    func reconcileTransactionIDs(
        _ transactionIDs: some Sequence<String>,
        profile: WalletProfile,
        walletStore: WalletStore
    ) async {
        let generation = activeProfileGeneration
        guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }

        let unresolved = Array(Set(transactionIDs.map { $0.lowercased() })).prefix(16)
        var unresolvedIDs = Array(unresolved)
        var resolved: [WalletTransaction] = []

        for attempt in 0..<3 where !unresolvedIDs.isEmpty {
            if attempt > 0 {
                let delay = attempt == 1 ? 2.0 : 5.0
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }

            guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
            var stillUnresolved: [String] = []
            for transactionID in unresolvedIDs {
                guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
                do {
                    if let indexed = try await transactionHistoryClient.transaction(
                        id: transactionID,
                        for: profile
                    ) {
                        guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
                        if indexed.reportedAcceptance == false || indexed.status == .confirmed || indexed.acceptingBlockBlueScore != nil {
                            resolved.append(indexed)
                        } else {
                            stillUnresolved.append(transactionID)
                        }
                    } else {
                        stillUnresolved.append(transactionID)
                    }
                } catch {
                    stillUnresolved.append(transactionID)
                }
            }
            unresolvedIDs = stillUnresolved
        }

        guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore),
              !resolved.isEmpty else { return }
        walletStore.mergeResolvedTransactions(resolved, profileID: profile.id)
    }

    func reconcileRecentOutgoingTransactions(
        removedOutpointIDs: Set<String> = [],
        addresses: [String],
        profile: WalletProfile,
        walletStore: WalletStore
    ) async {
        let generation = activeProfileGeneration
        guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }

        var request = outgoingReconciliationRequest(for: profile.id)
        request.outpointIDs.formUnion(removedOutpointIDs)
        request.addresses.formUnion(addresses)
        saveOutgoingReconciliationRequest(request, profileID: profile.id)

        guard !request.outpointIDs.isEmpty,
              !request.addresses.isEmpty else { return }

        for attempt in 0..<3 {
            if attempt > 0 {
                let delay = attempt == 1 ? 2.0 : 5.0
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
            }

            guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
            do {
                let transactions = try await transactionHistoryClient.recentTransactions(
                    for: Array(request.addresses),
                    spending: request.outpointIDs,
                    profile: profile
                )
                guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
                guard !transactions.isEmpty else { continue }
                walletStore.mergeResolvedTransactions(
                    transactions,
                    profileID: profile.id
                )
                clearOutgoingReconciliationRequest(profileID: profile.id)
                return
            } catch {
                // The indexer may trail the node briefly. Retry this small,
                // address-scoped lookup without starting a full history scan.
            }
        }
    }

    func reconcileTransactionsObservedByOtherWallets(
        profile: WalletProfile,
        walletStore: WalletStore
    ) async {
        let generation = activeProfileGeneration
        guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }

        let existingIDs = Set(walletStore.transactions.lazy
            .filter { $0.profileID == profile.id }
            .map { $0.transactionID.lowercased() })
        let candidateIDs = walletStore.transactions
            .filter {
                $0.profileID != profile.id
                    && !existingIDs.contains($0.transactionID.lowercased())
            }
            .sorted { $0.broadcastAt > $1.broadcastAt }
            .prefix(16)
            .map(\.transactionID)
        guard !candidateIDs.isEmpty else { return }

        do {
            let related = try await transactionHistoryClient.transactions(
                ids: candidateIDs,
                for: profile
            )
            guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore) else { return }
            walletStore.mergeResolvedTransactions(related, profileID: profile.id)
        } catch {
            // This is a repair path. Normal node-driven refresh remains active
            // and the next wallet selection or pull-to-refresh will retry.
        }
    }

    private struct OutgoingReconciliationRequest: Codable {
        var outpointIDs = Set<String>()
        var addresses = Set<String>()
    }

    private func outgoingReconciliationRequest(
        for profileID: UUID
    ) -> OutgoingReconciliationRequest {
        let fileName = outgoingReconciliationFileName(profileID: profileID)
        if let request = ProtectedWalletStorage.shared.load(
            OutgoingReconciliationRequest.self,
            fileName: fileName
        ) {
            return request
        }
        let legacyKey = outgoingReconciliationKeyPrefix + profileID.uuidString
        guard let data = UserDefaults.standard.data(forKey: legacyKey),
              let request = try? JSONDecoder().decode(
                  OutgoingReconciliationRequest.self,
                  from: data
              ) else { return OutgoingReconciliationRequest() }
        if ProtectedWalletStorage.shared.save(request, fileName: fileName) {
            UserDefaults.standard.removeObject(forKey: legacyKey)
        }
        return request
    }

    private func saveOutgoingReconciliationRequest(
        _ request: OutgoingReconciliationRequest,
        profileID: UUID
    ) {
        _ = ProtectedWalletStorage.shared.save(
            request,
            fileName: outgoingReconciliationFileName(profileID: profileID)
        )
    }

    private func clearOutgoingReconciliationRequest(profileID: UUID) {
        ProtectedWalletStorage.shared.remove(
            fileName: outgoingReconciliationFileName(profileID: profileID)
        )
        UserDefaults.standard.removeObject(
            forKey: outgoingReconciliationKeyPrefix + profileID.uuidString
        )
    }

    private func outgoingReconciliationFileName(profileID: UUID) -> String {
        "outgoing-reconciliation-\(profileID.uuidString.lowercased()).json"
    }

    private func discoverWalletHistory(
        profile: WalletProfile,
        engine: KasSignerEngine
    ) async throws -> WalletProfile {
        let generation = activeProfileGeneration
        try Task.checkCancellation()
        guard activeProfileID == profile.id else { throw CancellationError() }
        initialDiscoveryError = nil
        discoveryNotice = nil
        if profile.requiresInitialDiscovery { initialDiscoveryCheckpoint = nil }
        let result = try await Self.discoverHistoricalAddresses(
            profile: profile,
            extendAddresses: { profile, receiveCount, changeCount in
                try await engine.extendAddresses(for: profile, receiveCount: receiveCount, changeCount: changeCount)
            },
            activityLookup: { network, addresses in
                return try await self.transactionHistoryClient.activeAddresses(in: addresses, network: network, batchSize: profile.isTangemWallet ? 50 : 250)
            },
            progress: { progress in
                guard !Task.isCancelled, self.activeProfileID == profile.id,
                      self.activeProfileGeneration == generation else { return }
                self.initialDiscoveryProgress = progress
                self.initialDiscoveryStage = progress.fraction < 0.4 ? "Deriving wallet addresses" : "Scanning address history"
            }
        )
        try Task.checkCancellation()
        guard activeProfileID == profile.id, activeProfileGeneration == generation else { throw CancellationError() }
        if result.plan.reachedSafetyLimit {
            discoveryNotice = "This account has reached the supported 512-address discovery range. Existing discovered addresses remain usable, but KasSigner cannot safely prepare a full 50-address buffer beyond this point."
        }
        initialDiscoveryProgress = DiscoveryProgress(title: "Synchronizing wallet",
            detail: "Loading current UTXOs from the selected Kaspa node…", fraction: 0.68)
        initialDiscoveryStage = "Synchronizing UTXOs"
        return result.profile
    }

    static func discoverHistoricalAddresses(
        profile: WalletProfile,
        extendAddresses: (WalletProfile, Int, Int) async throws -> WalletImportResult,
        activityLookup: (KaspaNetwork, [String]) async throws -> Set<String>,
        now: Date = Date(),
        progress: (DiscoveryProgress) -> Void = { _ in }
    ) async throws -> (profile: WalletProfile, plan: DiscoveryPlan) {
        try Task.checkCancellation()
        guard let network = KaspaNetwork(rawValue: profile.network.lowercased()) else {
            throw TransactionHistoryError.unsupportedNetwork
        }
        let maximum = 512
        guard profile.receiveAddresses.count <= maximum, profile.changeAddresses.count <= maximum else {
            throw TransactionHistoryError.discoveryRangeExceeded
        }
        progress(DiscoveryProgress(title: "Discovering wallet", detail: "Deriving receive and change addresses…", fraction: 0.12))
        let candidates = try await extendAddresses(profile, max(0, maximum - profile.receiveAddresses.count),
                                                   max(0, maximum - profile.changeAddresses.count))
        try Task.checkCancellation()
        let allCandidates = candidates.receiveAddresses + candidates.changeAddresses
        guard candidates.kpub == profile.kpub,
              candidates.receiveAddresses.count >= maximum,
              candidates.changeAddresses.count >= maximum,
              allCandidates.allSatisfy({ $0.lowercased().hasPrefix(network.addressPrefix) }) else {
            throw TransactionHistoryError.invalidResponse
        }
        progress(DiscoveryProgress(title: "Scanning address history",
            detail: "Checking historical activity across both address chains…", fraction: 0.42))
        let active = try await activityLookup(network, allCandidates)
        try Task.checkCancellation()
        let normalizedActive = Set(active.map { $0.lowercased() })
        guard normalizedActive.isSubset(of: Set(allCandidates.map { $0.lowercased() })) else {
            throw TransactionHistoryError.invalidResponse
        }
        let plan = discoveryPlan(receiveAddresses: candidates.receiveAddresses, changeAddresses: candidates.changeAddresses,
            activeAddresses: active, currentNextReceiveIndex: profile.nextReceiveIndex,
            currentNextChangeIndex: profile.nextChangeIndex, trailingGap: 50, maximumAddressesPerChain: maximum)
        var discovered = profile
        discovered.receiveAddresses = Array(candidates.receiveAddresses.prefix(plan.receiveCount))
        discovered.changeAddresses = Array(candidates.changeAddresses.prefix(plan.changeCount))
        discovered.nextReceiveIndex = plan.nextReceiveIndex
        discovered.nextChangeIndex = plan.nextChangeIndex
        discovered.lastHistoricalDiscoveryAt = now
        discovered.earliestFreshReceiveIndex = discovered.receiveAddresses.firstIndex {
            !normalizedActive.contains($0.lowercased())
        }
        return (discovered, plan)
    }

    nonisolated static func discoveryPlan(
        receiveAddresses: [String],
        changeAddresses: [String],
        activeAddresses: Set<String>,
        currentNextReceiveIndex: Int,
        currentNextChangeIndex: Int,
        trailingGap: Int = 50,
        maximumAddressesPerChain: Int = 512
    ) -> DiscoveryPlan {
        let normalizedActive = Set(activeAddresses.map { $0.lowercased() })
        func highestActiveIndex(in addresses: [String]) -> Int? {
            addresses.indices.last {
                normalizedActive.contains(addresses[$0].lowercased())
            }
        }
        func retainedCount(
            highestIndex: Int?,
            currentNextIndex: Int,
            available: Int
        ) -> Int {
            let discoveryFrontier = max(
                currentNextIndex,
                (highestIndex ?? -1) + 1
            )
            return min(
                min(maximumAddressesPerChain, available),
                max(min(trailingGap, available), discoveryFrontier + trailingGap)
            )
        }

        let highestReceive = highestActiveIndex(in: receiveAddresses)
        let highestChange = highestActiveIndex(in: changeAddresses)
        let warningBoundary = maximumAddressesPerChain - trailingGap
        return DiscoveryPlan(
            receiveCount: retainedCount(
                highestIndex: highestReceive,
                currentNextIndex: currentNextReceiveIndex,
                available: receiveAddresses.count
            ),
            changeCount: retainedCount(
                highestIndex: highestChange,
                currentNextIndex: currentNextChangeIndex,
                available: changeAddresses.count
            ),
            nextReceiveIndex: max(
                currentNextReceiveIndex,
                (highestReceive ?? -1) + 1
            ),
            nextChangeIndex: max(
                currentNextChangeIndex,
                (highestChange ?? -1) + 1
            ),
            reachedSafetyLimit: max(
                currentNextReceiveIndex,
                (highestReceive ?? -1) + 1
            ) >= warningBoundary
                || max(
                    currentNextChangeIndex,
                    (highestChange ?? -1) + 1
                ) >= warningBoundary
        )
    }

    private func syncWithAddressDiscovery(
        profile: WalletProfile,
        walletStore: WalletStore,
        engine: KasSignerEngine,
        preferences: AppPreferences
    ) async throws -> (WalletSyncPayload, WalletProfile) {
        // Testnet hot wallets only need enough prederived change addresses for
        // the largest send type. Avoid expanding every account to the mainnet
        // discovery buffer before its first network refresh can complete.
        let generation = activeProfileGeneration
        let nodeContext = NodeContext(preferences)
        let nodeConfiguration = preferences.nodeConfiguration
        func ensureCurrent() throws {
            try Task.checkCancellation()
            guard isReconciliationCurrent(profile.id, generation: generation, walletStore: walletStore),
                  NodeContext(preferences) == nodeContext else { throw CancellationError() }
        }
        try ensureCurrent()
        let freshAddressBuffer = profile.network == KaspaNetwork.testnet10.rawValue ? 8 : 50
        let maximumAddressesPerChain = 512
        var current = profile

        for _ in 0..<64 {
            try Task.checkCancellation()

            let result: WalletSyncPayload
            if let walletSyncOverride {
                result = try await walletSyncOverride(current, nodeConfiguration)
            } else {
                result = try await engine.syncWallet(current, nodeConfiguration: nodeConfiguration)
            }

            try ensureCurrent()
            if let lastFundedReceive = result.balance.fundedReceiveIndices.max() {
                current.nextReceiveIndex = max(
                    current.nextReceiveIndex,
                    lastFundedReceive + 1
                )
            }
            if let lastFundedChange = result.balance.fundedChangeIndices.max() {
                current.nextChangeIndex = max(
                    current.nextChangeIndex,
                    lastFundedChange + 1
                )
            }

            let targetReceiveCount = min(
                maximumAddressesPerChain,
                current.nextReceiveIndex + freshAddressBuffer
            )
            let targetChangeCount = min(
                maximumAddressesPerChain,
                current.nextChangeIndex + freshAddressBuffer
            )
            let receiveCount = max(
                0,
                targetReceiveCount - current.receiveAddresses.count
            )
            let changeCount = max(
                0,
                targetChangeCount - current.changeAddresses.count
            )

            if receiveCount == 0 && changeCount == 0 {
                return (result, current)
            }

            let derived = try await engine.extendAddresses(
                for: current,
                receiveCount: receiveCount,
                changeCount: changeCount
            )
            try ensureCurrent()
            current.receiveAddresses = derived.receiveAddresses
            current.changeAddresses = derived.changeAddresses
            if !profile.requiresInitialDiscovery {
                walletStore.update(current)
                walletStore.setLastViewedReceiveIndex(
                    current.nextReceiveIndex,
                    for: current.id,
                    addressCount: current.receiveAddresses.count
                )
            }

            await Task.yield()
        }

        throw KasSignerEngine.EngineError.javascript(
            "Address discovery exceeded its safety limit."
        )
    }

    private func cancelRefreshRequests() {
        pendingHistoryReconciliation = nil
        if let run = historyRefreshRun,
           transactionHistoryProfilesInFlight[run.profileID] == run.generation,
           lastTransactionHistoryAttempt[run.profileID]?.generation == run.generation {
            lastTransactionHistoryAttempt.removeValue(forKey: run.profileID)
        }
        refreshRun?.request.completions.forEach { $0.cancel() }
        queuedRefresh?.completions.forEach { $0.cancel() }
        refreshRun?.task?.cancel()
        refreshRun = nil
        queuedRefresh = nil
        historyRefreshRun?.request.completions.forEach { $0.cancel() }
        queuedHistoryRefresh?.completions.forEach { $0.cancel() }
        historyRefreshRun?.task?.cancel()
        historyRefreshRun = nil
        queuedHistoryRefresh = nil
    }

    func reset() {
        activeProfileGeneration &+= 1
        virtualBlueScoreRefreshID = nil
        confirmationResolutionInFlight.removeAll()
        cancelRefreshRequests()
        historicalDiscoveryRun?.task.cancel()
        historicalDiscoveryRun = nil
        isCheckingHistoricalAddresses = false
        historicalDiscoveryError = nil
        lastHistoricalDiscoveryAttempt.removeAll()
        tangemHistoricalRetryAfter.removeAll()
        initialHistoryRun?.task.cancel()
        initialHistoryRun = nil
        transactionProgressStallTask?.cancel()
        transactionProgressStallTask = nil
        activeProfileID = nil
        lastRefreshAttempt = nil
        snapshot = nil
        feeEstimate = nil
        transactionHistoryError = nil
        transactionHistoryUpdatedAt = nil
        initialDiscoveryProgress = nil
        initialDiscoveryError = nil
        discoveryNotice = nil
        transactionHistoryProfilesInFlight.removeAll()
        initialHistoryReadyToRevealProfileID = nil
        pendingInitialHistoryPersistence = nil
        isRefreshingTransactionHistory = false
        transactionHistoryProgress = nil
        state = isNetworkAvailable ? .idle : .failed("No internet connection.")
    }

    private func friendlyMessage(for error: Error, preferences: AppPreferences) -> String {
        let message = error.localizedDescription.lowercased()

        if !isNetworkAvailable {
            return "No internet connection."
        }

        if preferences.activeNodeMode == .custom {
            if preferences.activeCustomNodeURL.isEmpty {
                return "Enter a custom Kaspa node URL in Settings."
            }
            if message.contains("wss://") || message.contains("ws://") {
                return "The custom node URL is invalid. Use a ws:// or wss:// address."
            }
            return "Unable to connect to your custom Kaspa node. Check its address and availability."
        }

        return "Unable to reach the Kaspa network. Check your internet connection and try again."
    }

    private func discoveryMessage(
        for error: Error,
        stage: String,
        preferences: AppPreferences
    ) -> String {
        let detail: String
        if let historyError = error as? TransactionHistoryError {
            detail = historyError.localizedDescription
        } else {
            detail = friendlyMessage(for: error, preferences: preferences)
        }
#if DEBUG
        print("Wallet discovery failed during \(stage): \(error.localizedDescription)")
#endif
        return "\(stage) failed. \(detail)"
    }
}

/// Authenticated historical body, without a claim of node acceptance or live funds.
struct ExternalPendingWithdrawalCandidate: Decodable, Equatable {
    let transactionID: String
    let sourceOutpoint: String
    let destinationAddress: String
    let pendingAddress: String
    let amount: UInt64
    let covenantID: String
    var outpoint: String { "\(transactionID):0" }
    var pendingRecord: ProtectedVault.PendingWithdrawal {
        .init(destinationAddress: destinationAddress, pendingAddress: pendingAddress,
              transactionID: transactionID, outputIndex: 0, covenantID: covenantID, amountSompi: amount)
    }
    enum CodingKeys: String, CodingKey {
        case transactionID = "transaction_id", sourceOutpoint = "source_outpoint"
        case destinationAddress = "destination_address", pendingAddress = "pending_address"
        case amount, covenantID = "covenant_id"
    }
}

struct VerifiedExternalPendingLifecycle: Equatable {
    let candidate: ExternalPendingWithdrawalCandidate
    let completion: VerifiedExternalPendingCompletion
}

struct VerifiedExternalPendingWithdrawal: Decodable, Equatable {
    let transactionID: String
    let sourceOutpoint: String
    let destinationAddress: String
    let pendingAddress: String
    let amount: UInt64
    let scriptPublicKey: [UInt8]
    let covenantID: String
    let pendingBlockDAAScore: UInt64
    var outpoint: String { "\(transactionID):0" }
    enum CodingKeys: String, CodingKey {
        case transactionID = "transaction_id", sourceOutpoint = "source_outpoint"
        case destinationAddress = "destination_address", pendingAddress = "pending_address"
        case amount, scriptPublicKey = "script_public_key", covenantID = "covenant_id"
        case pendingBlockDAAScore = "pending_block_daa_score"
    }
}

struct VerifiedExternalPendingCompletion: Decodable, Equatable {
    let transactionID: String
    let sourceOutpoint: String
    let outcome: ProtectedVault.PendingWithdrawal.CompletionOutcome
    enum CodingKeys: String, CodingKey {
        case transactionID = "transaction_id", sourceOutpoint = "source_outpoint", outcome
    }
}

struct VerifiedExternalRootCompletion: Decodable, Equatable {
    enum Outcome: String, Decodable { case approved, recovery }
    let transactionID: String
    let sourceOutpoint: String
    let outcome: Outcome
    enum CodingKeys: String, CodingKey {
        case transactionID = "transaction_id", sourceOutpoint = "source_outpoint", outcome
    }
}

struct VerifiedExternalTimeLockedClaim: Decodable, Equatable {
    let transactionID: String
    let sourceOutpoint: String
    enum CodingKeys: String, CodingKey { case transactionID = "transaction_id", sourceOutpoint = "source_outpoint" }
}

enum ExternalVaultDiscoveryError: LocalizedError {
    case incompleteHistory, changedDuringRefresh, missingPendingOutput, claimVerificationPending
    var errorDescription: String? {
        switch self {
        case .incompleteHistory: "Vault history is incomplete. Retry to verify pending withdrawals."
        case .claimVerificationPending: "The vault spend is not yet verified. Retry after the node and history service update."
        case .changedDuringRefresh: "Vault or network changed during refresh. Refresh again."
        case .missingPendingOutput: "The pending output is not currently visible on the node. Refresh to verify its status."
        }
    }
}

/// Indexer data supplies hints only. Complete bodies are hashed and the exact
/// live output is verified by the configured node before a result is returned.
@MainActor
struct ExternalVaultDiscoveryClient {
    let network: KaspaNetwork
    let session: URLSession
    let cachedBody: ((String) async throws -> String?)?
    let fetchBody: ((String, [String]) async throws -> String)?
    let fetch: ((URLRequest) async throws -> (Data, HTTPURLResponse))?
    init(network: KaspaNetwork = .testnet10, session: URLSession = .shared, cachedBody: ((String) async throws -> String?)? = nil, fetchBody: ((String, [String]) async throws -> String)? = nil, fetch: ((URLRequest) async throws -> (Data, HTTPURLResponse))? = nil) {
        self.network = network; self.session = session; self.cachedBody = cachedBody; self.fetchBody = fetchBody; self.fetch = fetch
    }
    struct Hint: Decodable {
        let transactionID: String?
        let blockHashes: [String]?
        let inputs: [IndexedTransactionInput]?
        enum CodingKeys: String, CodingKey {
            case transactionID = "transaction_id", blockHashes = "block_hash", inputs
        }
    }
    nonisolated static func validID(_ id: String) -> Bool { id.count == 64 && id.allSatisfy(\.isHexDigit) }

    func history(address: String) async throws -> [Hint] {
        guard address.hasPrefix(network.addressPrefix) else { throw ExternalVaultDiscoveryError.incompleteHistory }
        var cursor: String?
        var seen = Set<String>()
        var result: [Hint] = []
        for _ in 0..<100 {
            try Task.checkCancellation()
            let (data, response) = try await request(KaspaIndexerAPI.historyPage(address: address, network: network, before: cursor))
            let page = try JSONDecoder().decode([Hint].self, from: data)
            guard page.allSatisfy({ $0.transactionID.map(Self.validID) == true && $0.inputs != nil }) else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            result.append(contentsOf: page)
            guard let next = response.value(forHTTPHeaderField: "X-Next-Page-Before"), !next.isEmpty else { return result }
            guard UInt64(next) != nil, seen.insert(next).inserted else { throw ExternalVaultDiscoveryError.incompleteHistory }
            cursor = next
        }
        throw ExternalVaultDiscoveryError.incompleteHistory
    }

    func discover(vault: ProtectedVault,
                  inspectMissing: ((String, String, String, String, [String]) async throws -> Void)? = nil,
                  verify: (String, String, String, String) async throws -> VerifiedExternalPendingWithdrawal?) async throws -> [VerifiedExternalPendingWithdrawal] {
        guard let address = vault.vaultAddress, address.hasPrefix(network.addressPrefix),
              let root = vault.redeemScriptHex else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let hints = try await history(address: address)
        var blocks: [String: [[String: Any]]] = [:]
        var found: [String: VerifiedExternalPendingWithdrawal] = [:]
        for hint in hints {
            try Task.checkCancellation()
            guard let id = hint.transactionID?.lowercased() else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard let inputs = hint.inputs else { throw ExternalVaultDiscoveryError.incompleteHistory }
            // Missing resolved addresses cannot silently classify a spend as a deposit.
            guard inputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard inputs.contains(where: { $0.previousOutpointAddress?.caseInsensitiveCompare(address) == .orderedSame }) else { continue }
            let spend = try await body(id: id, hint: hint, blocks: &blocks)
            guard let rawInputs = spend["inputs"] as? [[String: Any]], rawInputs.count == 1,
                  let outpoint = rawInputs[0]["previousOutpoint"] as? [String: Any],
                  let sourceID = outpoint["transactionId"] as? String, Self.validID(sourceID) else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            let parent = try await body(id: sourceID, hint: nil, blocks: &blocks)
            let parentJSON = try Self.encodeBody(parent)
            let spendJSON = try Self.encodeBody(spend)
            if let candidate = try await verify(root, parentJSON, spendJSON, id) {
                guard candidate.transactionID.caseInsensitiveCompare(id) == .orderedSame,
                      candidate.pendingAddress.hasPrefix(network.addressPrefix),
                      candidate.destinationAddress.hasPrefix(network.addressPrefix),
                      candidate.pendingBlockDAAScore > 0 else { throw ExternalVaultDiscoveryError.incompleteHistory }
                if let previous = found[candidate.outpoint], previous != candidate { throw ExternalVaultDiscoveryError.incompleteHistory }
                found[candidate.outpoint] = candidate
            } else if let inspectMissing {
                try await inspectMissing(root, parentJSON, spendJSON, id, hint.blockHashes ?? [])
            }
        }
        return found.values.sorted { $0.outpoint < $1.outpoint }
    }

    /// Only missing *known* pending outputs are investigated. Absence, indexer
    /// status and block inclusion cannot complete a record without node acceptance.
    func discoverCompletions(vault: ProtectedVault, missing: [ProtectedVault.PendingWithdrawal],
        verify: (ProtectedVault.PendingWithdrawal, String, String, String, String) async throws -> VerifiedExternalPendingCompletion?) async throws -> [VerifiedExternalPendingCompletion] {
        var blocks: [String: [[String: Any]]] = [:]
        var histories: [String: [Hint]] = [:]
        var found: [VerifiedExternalPendingCompletion] = []
        for pending in missing {
            guard let source = pending.pendingOutpoint else { throw ExternalVaultDiscoveryError.incompleteHistory }
            if histories[pending.pendingAddress] == nil { histories[pending.pendingAddress] = try await history(address: pending.pendingAddress) }
            let parent = try await body(id: pending.transactionID, hint: nil, blocks: &blocks)
            var matches: [VerifiedExternalPendingCompletion] = []
            for hint in histories[pending.pendingAddress] ?? [] {
                try Task.checkCancellation()
                guard let inputs = hint.inputs, inputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
                guard inputs.contains(where: { $0.previousOutpointAddress?.caseInsensitiveCompare(pending.pendingAddress) == .orderedSame }) else { continue }
                guard let id = hint.transactionID, let hashes = hint.blockHashes, !hashes.isEmpty,
                      hashes.count <= 100, hashes.allSatisfy(Self.validID) else { throw ExternalVaultDiscoveryError.incompleteHistory }
                let spend = try await body(id: id, hint: hint, blocks: &blocks)
                guard let raw = spend["inputs"] as? [[String: Any]] else { throw ExternalVaultDiscoveryError.incompleteHistory }
                // Same-address siblings are separate withdrawals; inspect the exact outpoint.
                let spendsSource = raw.contains { input in
                    guard let outpoint = input["previousOutpoint"] as? [String: Any],
                          let tx = outpoint["transactionId"] as? String else { return false }
                    let index = (outpoint["index"] as? NSNumber)?.stringValue ?? outpoint["index"] as? String
                    return "\(tx):\(index ?? "")".caseInsensitiveCompare(source) == .orderedSame
                }
                guard spendsSource else { continue }
                for hash in hashes {
                    if let completion = try await verify(pending, Self.encodeBody(parent), Self.encodeBody(spend), id, hash) {
                        guard completion.transactionID.caseInsensitiveCompare(id) == .orderedSame,
                              completion.sourceOutpoint.caseInsensitiveCompare(source) == .orderedSame else { throw ExternalVaultDiscoveryError.incompleteHistory }
                        if !matches.contains(completion) { matches.append(completion) }
                        break
                    }
                }
            }
            guard matches.count == 1 else { throw ExternalVaultDiscoveryError.missingPendingOutput }
            found.append(matches[0])
        }
        return found
    }

    /// Recover exact source identities for old receipts as well as the new journal.
    /// Body authentication is mandatory even when the source is now live again.
    func inspectRecordedRoots(vault: ProtectedVault,
        inspect: (String, String, String, String) async throws -> VerifiedExternalRootCompletion) async throws -> [VerifiedExternalRootCompletion] {
        var ids = Set((vault.spendReceipts ?? []).filter {
            $0.invalidatedAt == nil && ($0.kind == .approved || $0.kind == .recovery)
        }.map(\.transactionID))
        if let legacy = vault.approvedWithdrawalTransactionID,
           !(vault.spendReceipts ?? []).contains(where: { $0.transactionID.caseInsensitiveCompare(legacy) == .orderedSame }) { ids.insert(legacy) }
        var blocks: [String:[[String:Any]]] = [:], result: [VerifiedExternalRootCompletion] = []
        for id in ids.sorted() {
            guard Self.validID(id) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let spend = try await body(id: id, hint: nil, blocks: &blocks)
            guard let inputs = spend["inputs"] as? [[String:Any]], inputs.count == 1,
                  let point = inputs[0]["previousOutpoint"] as? [String:Any], let parentID = point["transactionId"] as? String,
                  let index = (point["index"] as? NSNumber)?.stringValue ?? point["index"] as? String,
                  UInt32(index) != nil else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let source = "\(parentID.lowercased()):\(index)"
            let parent = try await body(id: parentID, hint: nil, blocks: &blocks)
            let proof = try await inspect(Self.encodeBody(parent), Self.encodeBody(spend), id, source)
            guard proof.transactionID.caseInsensitiveCompare(id) == .orderedSame,
                  proof.sourceOutpoint.caseInsensitiveCompare(source) == .orderedSame,
                  (vault.spendReceipts ?? []).filter({ $0.transactionID.caseInsensitiveCompare(id) == .orderedSame }).allSatisfy({
                      $0.sourceOutpoint.caseInsensitiveCompare(source) == .orderedSame
                  }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            result.append(proof)
        }
        return result
    }

    func discoverRootCompletions(vault: ProtectedVault, missing: Set<String>,
        verify: (String, String, String, String, String) async throws -> VerifiedExternalRootCompletion?) async throws -> [VerifiedExternalRootCompletion] {
        guard let address = vault.vaultAddress, address.hasPrefix(network.addressPrefix) else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let hints = try await history(address: address)
        var blocks: [String: [[String: Any]]] = [:]
        var found: [String: VerifiedExternalRootCompletion] = [:]
        for hint in hints {
            try Task.checkCancellation()
            guard let inputs = hint.inputs, inputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard inputs.contains(where: { $0.previousOutpointAddress?.caseInsensitiveCompare(address) == .orderedSame }) else { continue }
            guard let id = hint.transactionID, let hashes = hint.blockHashes, !hashes.isEmpty,
                  hashes.count <= 100, hashes.allSatisfy(Self.validID) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let spend = try await body(id: id, hint: hint, blocks: &blocks)
            guard let raw = spend["inputs"] as? [[String: Any]], raw.count == 1,
                  let outpoint = raw[0]["previousOutpoint"] as? [String: Any],
                  let sourceID = outpoint["transactionId"] as? String, Self.validID(sourceID),
                  let sourceIndex = (outpoint["index"] as? NSNumber)?.stringValue ?? outpoint["index"] as? String else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            let source = "\(sourceID.lowercased()):\(sourceIndex)"
            guard missing.contains(source) else { continue }
            // A delay-start is not a terminal spend. Entirely missed pending
            // lifecycles remain an explicit incomplete-history failure.
            guard let outputs = spend["outputs"] as? [[String: Any]], outputs.count == 1,
                  let spk = outputs[0]["scriptPublicKey"] as? [String: Any],
                  let script = spk["scriptPublicKey"] as? String else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard script.count == 68, script.hasPrefix("20"), script.hasSuffix("ac") else { continue }
            let parent = try await body(id: sourceID, hint: nil, blocks: &blocks)
            for hash in hashes {
                if let completion = try await verify(Self.encodeBody(parent), Self.encodeBody(spend), id, source, hash) {
                    guard completion.transactionID.caseInsensitiveCompare(id) == .orderedSame,
                          completion.sourceOutpoint == source else { throw ExternalVaultDiscoveryError.incompleteHistory }
                    if let previous = found[source], previous != completion { throw ExternalVaultDiscoveryError.incompleteHistory }
                    found[source] = completion
                    break
                }
            }
        }
        guard Set(found.keys) == missing else { throw ExternalVaultDiscoveryError.incompleteHistory }
        return found.values.sorted { $0.sourceOutpoint < $1.sourceOutpoint }
    }

    func discoverTimeLockedClaim(draft: TimeLockedVaultSetupDraft,
        verify: (String, String, String, String) async throws -> VerifiedExternalTimeLockedClaim?) async throws -> VerifiedExternalTimeLockedClaim? {
        guard let address = draft.vaultAddress, address.hasPrefix(network.addressPrefix),
              let funding = draft.fundingTransactionID, Self.validID(funding) else { throw ExternalVaultDiscoveryError.incompleteHistory }
        var blocks: [String: [[String: Any]]] = [:]
        let parent = try await body(id: funding, hint: nil, blocks: &blocks)
        let hints = try await history(address: address)
        var found: VerifiedExternalTimeLockedClaim?
        for hint in hints {
            try Task.checkCancellation()
            guard let inputs = hint.inputs, inputs.allSatisfy({ $0.previousOutpointAddress != nil }) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard inputs.contains(where: { $0.previousOutpointAddress?.caseInsensitiveCompare(address) == .orderedSame }) else { continue }
            guard let id = hint.transactionID, let hashes = hint.blockHashes, !hashes.isEmpty,
                  hashes.count <= 100, hashes.allSatisfy(Self.validID) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            let spend = try await body(id: id, hint: hint, blocks: &blocks)
            guard let raw = spend["inputs"] as? [[String:Any]], raw.count == 1,
                  let outpoint = raw[0]["previousOutpoint"] as? [String:Any],
                  let sourceID = outpoint["transactionId"] as? String,
                  let indexText = (outpoint["index"] as? NSNumber)?.stringValue ?? outpoint["index"] as? String,
                  let index = UInt32(indexText) else { throw ExternalVaultDiscoveryError.incompleteHistory }
            guard sourceID.caseInsensitiveCompare(funding) == .orderedSame,
                  draft.fundingOutputIndex == nil || draft.fundingOutputIndex == index else { continue }
            let source = "\(funding.lowercased()):\(index)"
            for hash in hashes {
                if let claim = try await verify(Self.encodeBody(parent), Self.encodeBody(spend), id, hash) {
                    guard claim.transactionID.caseInsensitiveCompare(id) == .orderedSame,
                          claim.sourceOutpoint == source else { throw ExternalVaultDiscoveryError.incompleteHistory }
                    if let previous = found, previous != claim { throw ExternalVaultDiscoveryError.incompleteHistory }
                    found = claim
                    break
                }
            }
        }
        return found
    }

    private func body(id: String, hint: Hint?, blocks: inout [String: [[String: Any]]]) async throws -> [String: Any] {
        for transactions in blocks.values {
            if let cached = transactions.first(where: {
                (($0["verboseData"] as? [String: Any])?["transactionId"] as? String)?.caseInsensitiveCompare(id) == .orderedSame
            }) { return cached }
        }
        if let json = try await cachedBody?(id) {
            guard let data = json.data(using: .utf8), data.count <= 20_000_000,
                  let transaction = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            var cached = transaction
            cached["verboseData"] = ["transactionId": id]
            blocks[id, default: []].append(cached)
            return cached
        }
        let metadata: Hint
        if let hint { metadata = hint }
        else {
            let (data, _) = try await request(KaspaIndexerAPI.transaction(id: id, network: network))
            metadata = try JSONDecoder().decode(Hint.self, from: data)
            guard metadata.transactionID?.caseInsensitiveCompare(id) == .orderedSame else { throw ExternalVaultDiscoveryError.incompleteHistory }
        }
        guard let hashes = metadata.blockHashes, !hashes.isEmpty, hashes.count <= 100,
              hashes.allSatisfy(Self.validID) else { throw ExternalVaultDiscoveryError.incompleteHistory }
        if let fetchBody {
            let json = try await fetchBody(id, hashes)
            guard let data = json.data(using: .utf8), data.count <= 20_000_000,
                  let transaction = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ExternalVaultDiscoveryError.incompleteHistory
            }
            // The node reader recomputes the requested ID. Retain it solely as
            // a per-refresh body cache; acceptance remains a separate proof.
            var cached = transaction
            cached["verboseData"] = ["transactionId": id]
            blocks[hashes[0], default: []].append(cached)
            return cached
        }
        for hash in hashes {
            if blocks[hash] == nil {
                var components = URLComponents(url: KaspaIndexerAPI.baseURL(network: network).appending(path: "blocks").appending(path: hash), resolvingAgainstBaseURL: false)!
                components.queryItems = [URLQueryItem(name: "includeTransactions", value: "true")]
                let (data, _) = try await request(URLRequest(url: components.url!))
                guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let transactions = object["transactions"] as? [[String: Any]] else { throw ExternalVaultDiscoveryError.incompleteHistory }
                blocks[hash] = transactions
            }
            if let transaction = blocks[hash]?.first(where: {
                (($0["verboseData"] as? [String: Any])?["transactionId"] as? String)?.caseInsensitiveCompare(id) == .orderedSame
            }) { return transaction }
        }
        throw ExternalVaultDiscoveryError.incompleteHistory
    }

    static func encodeBody(_ body: [String: Any]) throws -> String {
        // NSNumber retains UInt64 exactly. Convert integers to decimal strings
        // before crossing JS, where Number cannot preserve all u64 values.
        func preserve(_ value: Any) -> Any {
            if let object = value as? [String: Any] { return object.mapValues(preserve) }
            if let array = value as? [Any] { return array.map(preserve) }
            if let number = value as? NSNumber { return number.stringValue }
            return value
        }
        let data = try JSONSerialization.data(withJSONObject: preserve(body), options: [.sortedKeys])
        guard let json = String(data: data, encoding: .utf8) else { throw ExternalVaultDiscoveryError.incompleteHistory }
        return json
    }
    private func request(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var request = request; request.timeoutInterval = 30
        let data: Data
        let response: URLResponse
        if let fetch { (data, response) = try await fetch(request) }
        else { (data, response) = try await session.data(for: request) }
        try Testnet10AddressActivityClient.validate(response)
        guard data.count <= 20_000_000, let response = response as? HTTPURLResponse else { throw ExternalVaultDiscoveryError.incompleteHistory }
        return (data, response)
    }
}
