import Foundation
import Combine

/// A fixed window measured from the first event. Further events never move its
/// deadline, so continuous traffic cannot starve delivery.
@MainActor
final class RPCNotificationBatcher {
    private var task: Task<Void, Never>?
    private var runID: UUID?
    private let pause: () async throws -> Void

    init(pause: @escaping () async throws -> Void = { try await Task.sleep(for: .milliseconds(150)) }) {
        self.pause = pause
    }

    func enqueue(_ deliver: @escaping () -> Void) {
        guard task == nil else { return }
        let id = UUID()
        runID = id
        task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.runID == id { self.task = nil; self.runID = nil }
            }
            do { try await self.pause() } catch { return }
            guard !Task.isCancelled, self.runID == id else { return }
            self.task = nil
            self.runID = nil
            deliver()
        }
    }

    func cancel() {
        runID = nil
        task?.cancel()
        task = nil
    }
}

protocol LiveRPCSocket: AnyObject {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: LiveRPCSocket {}

@MainActor
final class KaspaLiveRPCService: ObservableObject {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var notificationVersion = 0
    private(set) var sinkBlueScore: UInt64?
    let sinkBlueScorePublisher = CurrentValueSubject<UInt64?, Never>(nil)

    private struct Configuration: Equatable {
        let profileID: UUID
        let nodeURL: URL
        let addresses: [String]
        let usesKip22Subscriptions: Bool
        let usesTangemSubscriptions: Bool
    }

    private var socket: (any LiveRPCSocket)?
    private var blueScoreSocket: (any LiveRPCSocket)?
    private var receiveTask: Task<Void, Never>?
    private var blueScoreReceiveTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private let notificationBatcher: RPCNotificationBatcher
    private let makeSocket: (URL) -> any LiveRPCSocket
    private let subscriptionRequest: ((String, UInt64) async throws -> Data)?
    private let reconnectPause: (Double) async throws -> Void
    private var pendingSubscriptionIDs = Set<UInt64>()
    private var configuration: Configuration?
    private var generation = UUID()
    private var reconnectAttempt = 0
    private var runtimeActive = true
    private var networkAvailable = true

    init(
        makeSocket: @escaping (URL) -> any LiveRPCSocket = { URLSession.shared.webSocketTask(with: $0) },
        subscriptionRequest: ((String, UInt64) async throws -> Data)? = nil,
        notificationBatcher: RPCNotificationBatcher? = nil,
        reconnectPause: @escaping (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.makeSocket = makeSocket
        self.subscriptionRequest = subscriptionRequest
        self.notificationBatcher = notificationBatcher ?? RPCNotificationBatcher()
        self.reconnectPause = reconnectPause
    }

    func configure(
        profile: WalletProfile,
        nodeURL: String,
        engine: KasSignerEngine,
        additionalAddresses: [String] = []
    ) async {
        guard !profile.isTangemWallet || KaspaNetwork(rawValue: profile.network) != nil else {
            stop(state: .failed("Unsupported Tangem subscription network."))
            return
        }
        let addresses = Array(Set(
            profile.receiveAddresses + profile.changeAddresses + additionalAddresses
        )).sorted()

        guard let url = URL(string: nodeURL),
              ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              !addresses.isEmpty
        else {
            stop(state: .failed("The resolved Kaspa node URL is invalid."))
            return
        }

        let next = Configuration(
            profileID: profile.id,
            nodeURL: url,
            addresses: addresses,
            usesKip22Subscriptions: profile.isKip22Wallet,
            usesTangemSubscriptions: profile.isTangemWallet
        )

        guard next != configuration || socket == nil else { return }
        debugLog(
            "Configuring \(addresses.count) addresses on \(url.absoluteString)"
        )
        configuration = next
        reconnectAttempt = 0
        await connect(engine: engine, isReconnect: false)
    }

    func setRuntimeActive(_ active: Bool, engine: KasSignerEngine) async {
        runtimeActive = active

        if active {
            guard configuration != nil, socket == nil else { return }
            await connect(engine: engine, isReconnect: true)
        } else {
            disconnect(preservingConfiguration: true)
            state = .idle
        }
    }

    func setNetworkAvailable(_ available: Bool, engine: KasSignerEngine) async {
        guard networkAvailable != available else { return }
        networkAvailable = available

        if available {
            guard runtimeActive, configuration != nil else { return }
            debugLog("Network restored; reconnecting immediately")
            disconnect(preservingConfiguration: true)
            await connect(engine: engine, isReconnect: true)
        } else {
            debugLog("Network unavailable; suspending reconnect attempts")
            disconnect(preservingConfiguration: true)
            state = .failed("No internet connection.")
        }
    }

    func reset() {
        configuration = nil
        reconnectAttempt = 0
        stop(state: .idle)
    }

    private func connect(engine: KasSignerEngine, isReconnect: Bool) async {
        guard runtimeActive, networkAvailable, let configuration else { return }

        disconnect(preservingConfiguration: true)
        state = isReconnect ? .reconnecting : .connecting

        let connectionGeneration = generation
        let socket = makeSocket(configuration.nodeURL)
        self.socket = socket
        pendingSubscriptionIDs = Set(configuration.addresses.indices.map { UInt64($0 + 1) })
        debugLog(
            "\(isReconnect ? "Reconnecting" : "Connecting") to "
                + configuration.nodeURL.absoluteString
        )
        socket.resume()

        do {
            for (offset, address) in configuration.addresses.enumerated() {
                try Task.checkCancellation()
                guard generation == connectionGeneration else { return }

                let request: Data
                if let subscriptionRequest {
                    request = try await subscriptionRequest(address, UInt64(offset + 1))
                } else {
                    request = try await engine.buildUTXOSubscriptionRequest(address: address, requestID: UInt64(offset + 1), tangem: configuration.usesTangemSubscriptions, kip22: configuration.usesKip22Subscriptions)
                }
                try Task.checkCancellation()
                guard generation == connectionGeneration else { return }
                try await socket.send(.data(request))
                debugLog(
                    "Sent subscription \(offset + 1)/"
                        + "\(configuration.addresses.count) (\(request.count) bytes)"
                )
            }

            try Task.checkCancellation()
            guard generation == connectionGeneration else { return }
            state = .connected
            debugLog("Native RPC stream connected and subscriptions sent")
            startReceiving(
                from: socket,
                generation: connectionGeneration,
                engine: engine
            )
            startBlueScoreStream(
                nodeURL: configuration.nodeURL,
                generation: connectionGeneration
            )
        } catch is CancellationError {
            if generation == connectionGeneration {
                disconnect(preservingConfiguration: true)
                state = .idle
            }
            return
        } catch {
            guard generation == connectionGeneration else { return }
            handleDisconnect(error, engine: engine)
        }
    }

    private func startReceiving(
        from socket: any LiveRPCSocket,
        generation connectionGeneration: UUID,
        engine: KasSignerEngine
    ) {
        receiveTask?.cancel()
        receiveTask = Task { @MainActor [weak self] in
            guard let self else { return }

            do {
                while !Task.isCancelled,
                      self.generation == connectionGeneration {
                    let message = try await socket.receive()
                    guard self.generation == connectionGeneration else { return }
                    switch message {
                    case .data(let data):
                        self.debugLog("Received binary RPC frame (\(data.count) bytes)")
                    case .string(let text):
                        self.debugLog("Received text RPC frame (\(text.utf8.count) bytes)")
                    @unknown default:
                        self.debugLog("Received unknown RPC frame")
                    }
                    let frame = Self.classify(message)
                    switch frame {
                    case .walletChanged:
                        self.scheduleNotification()
                    case .acknowledgement(let id):
                        if self.pendingSubscriptionIDs.remove(id) != nil,
                           self.pendingSubscriptionIDs.isEmpty {
                            self.reconnectAttempt = 0
                            // One catch-up after the server registered all
                            // addresses closes the query-to-subscription gap.
                            self.scheduleNotification()
                        }
                    case .subscriptionError, .malformed:
                        self.handleDisconnect(LiveRPCError.invalidSubscriptionResponse, engine: engine)
                        return
                    case .unrelated:
                        break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == connectionGeneration else { return }
                self.handleDisconnect(error, engine: engine)
            }
        }
    }

    private func handleDisconnect(_ error: Error, engine: KasSignerEngine) {
        disconnect(preservingConfiguration: true)

        guard runtimeActive, networkAvailable, configuration != nil else {
            state = .idle
            return
        }

        reconnectAttempt += 1
        state = .failed(error.localizedDescription)
        let delay = min(pow(2.0, Double(reconnectAttempt - 1)), 30.0)
        debugLog(
            "RPC stream failed: \(error.localizedDescription); retrying in \(delay)s"
        )

        let pause = reconnectPause
        reconnectTask = Task { @MainActor [weak self] in
            do { try await pause(delay) } catch { return }
            guard let self,
                  !Task.isCancelled,
                  self.runtimeActive,
                  self.networkAvailable else { return }
            self.reconnectTask = nil
            await self.connect(engine: engine, isReconnect: true)
        }
    }

    private func startBlueScoreStream(
        nodeURL: URL,
        generation connectionGeneration: UUID
    ) {
        blueScoreReceiveTask?.cancel()
        blueScoreSocket?.cancel(with: .goingAway, reason: nil)

        let socket = makeSocket(nodeURL)
        blueScoreSocket = socket
        socket.resume()

        blueScoreReceiveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let request = Self.sinkBlueScoreSubscriptionRequest(requestID: 1)
                try await socket.send(.data(request))
                self.debugLog("Sent isolated sink blue score subscription")

                while !Task.isCancelled,
                      self.generation == connectionGeneration {
                    let message = try await socket.receive()
                    guard self.generation == connectionGeneration else { return }
                    if case .data(let data) = message,
                       let score = Self.sinkBlueScore(from: data) {
                        self.sinkBlueScore = score
                        self.sinkBlueScorePublisher.send(score)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.generation == connectionGeneration else { return }
                self.debugLog(
                    "Isolated sink blue score stream failed: \(error.localizedDescription)"
                )
                socket.cancel(with: .goingAway, reason: nil)
                if self.blueScoreSocket === socket {
                    self.blueScoreSocket = nil
                }
            }
        }
    }

    private func scheduleNotification() {
        let connectionGeneration = generation
        notificationBatcher.enqueue { [weak self] in
            guard let self, self.generation == connectionGeneration else { return }
            self.notificationVersion &+= 1
        }
    }

    private func stop(state: State) {
        disconnect(preservingConfiguration: false)
        self.state = state
    }

    private func disconnect(preservingConfiguration: Bool) {
        generation = UUID()
        receiveTask?.cancel()
        receiveTask = nil
        blueScoreReceiveTask?.cancel()
        blueScoreReceiveTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        notificationBatcher.cancel()
        pendingSubscriptionIDs.removeAll()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        blueScoreSocket?.cancel(with: .goingAway, reason: nil)
        blueScoreSocket = nil

        if !preservingConfiguration {
            configuration = nil
            sinkBlueScore = nil
            sinkBlueScorePublisher.send(nil)
        }
    }

    enum Frame: Equatable {
        case walletChanged
        case acknowledgement(UInt64)
        case unrelated
        case subscriptionError
        case malformed
    }

    private enum LiveRPCError: LocalizedError {
        case invalidSubscriptionResponse
        var errorDescription: String? { "The Kaspa node returned an invalid subscription response." }
    }

    static func classify(_ message: URLSessionWebSocketTask.Message) -> Frame {
        switch message {
        case .data(let data): return classify(data)
        case .string(let text):
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .malformed }
            if let error = object["error"], !(error is NSNull) { return .subscriptionError }
            if let id = object["id"] as? NSNumber {
                let method = object["method"] as? String
                return method == "subscribe" || method == "notifyUtxosChanged"
                    ? .acknowledgement(id.uint64Value) : .unrelated
            }
            guard object["id"] == nil || object["id"] is NSNull,
                  object["params"] != nil else { return .unrelated }
            return ["utxosChangedNotification", "pruningPointUtxoSetOverrideNotification"]
                .contains(object["method"] as? String ?? "") ? .walletChanged : .unrelated
        @unknown default: return .malformed
        }
    }

    static func classify(_ data: Data) -> Frame {
        // https://github.com/workflow-rs/workflow-rs/blob/master/rpc/src/messages.rs
        // Option<u64> id, u8 kind,
        // Option<RpcApiOps> op. Never scan payload bytes for header patterns.
        // https://github.com/kaspanet/rusty-kaspa/blob/master/rpc/core/src/api/ops.rs
        // UtxosChangedNotification = 64,
        // PruningPointUtxoSetOverrideNotification = 67; subscription ops 3/12.
        let bytes = [UInt8](data.prefix(13))
        guard let idTag = bytes.first, idTag <= 1 else { return .malformed }
        var offset = 1
        var id: UInt64?
        if idTag == 1 {
            guard bytes.count >= offset + 8 else { return .malformed }
            id = UInt64(littleEndianBytes: bytes, at: offset)
            offset += 8
        }
        guard bytes.count > offset + 1 else { return .malformed }
        let kind = bytes[offset]
        let opTag = bytes[offset + 1]
        offset += 2
        guard opTag <= 1 else { return .malformed }
        var op: UInt8?
        if opTag == 1 {
            guard bytes.count > offset else { return .malformed }
            op = bytes[offset]
            offset += 1
        }
        switch kind {
        case 0:
            if let id, op == 3 || op == 12 { return .acknowledgement(id) }
            return .unrelated
        case 1: return .subscriptionError
        case 0xff:
            guard id == nil, let op, data.count > offset else { return .malformed }
            return op == 64 || op == 67 ? .walletChanged : .unrelated
        default: return .malformed
        }
    }

    static func containsWalletNotification(_ notifications: Any?) -> Bool {
        guard let frames = notifications as? [String] else { return false }
        // The bundled rpc_session_take_notifications export returns hex frames.
        // Only a header and one payload byte are needed to classify an event.
        return frames.contains { frame in
            let hex = frame.hasPrefix("0x") ? frame.dropFirst(2) : frame[...]
            guard !hex.isEmpty, hex.count.isMultiple(of: 2) else { return false }
            let prefix = Array(hex.prefix(26))
            var data = Data()
            for index in stride(from: 0, to: prefix.count, by: 2) {
                guard let byte = UInt8(String(prefix[index...index + 1]), radix: 16) else { return false }
                data.append(byte)
            }
            return classify(data) == .walletChanged
        }
    }

    static func sinkBlueScoreSubscriptionRequest(
        requestID: UInt64
    ) -> Data {
        var innerScope = Data()
        innerScope.appendLittleEndian(UInt16(1))

        var scope = Data()
        scope.appendLittleEndian(UInt16(1))
        scope.appendLittleEndian(UInt32(5))
        scope.appendLengthPrefixed(innerScope)

        var request = Data([1])
        request.appendLittleEndian(requestID)
        request.append(3)
        request.appendLengthPrefixed(scope)
        return request
    }

    static func sinkBlueScore(from data: Data) -> UInt64? {
        let bytes = [UInt8](data)
        guard bytes.count >= 18 else { return nil }

        for index in 0...(bytes.count - 18) {
            guard bytes[index] == 1,
                  bytes[index + 1] == 0,
                  bytes[index + 2] == 5,
                  bytes[index + 3] == 0 else { continue }

            let nestedLength = UInt32(littleEndianBytes: bytes, at: index + 4)
            guard nestedLength >= 10,
                  bytes[index + 8] == 1,
                  bytes[index + 9] == 0 else { continue }

            let score = UInt64(littleEndianBytes: bytes, at: index + 10)
            if score > 0 { return score }
        }
        return nil
    }

    private func debugLog(_ message: String) {
#if DEBUG
        print("[KasSigner Live RPC] \(message)")
#endif
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var littleEndian = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndian) { append(contentsOf: $0) }
    }

    mutating func appendLengthPrefixed(_ data: Data) {
        appendLittleEndian(UInt32(data.count))
        append(data)
    }
}

private extension FixedWidthInteger {
    init(littleEndianBytes bytes: [UInt8], at offset: Int) {
        self = bytes[offset..<(offset + MemoryLayout<Self>.size)]
            .enumerated()
            .reduce(0) { partial, element in
                partial | (Self(element.element) << (element.offset * 8))
            }
    }
}

/// The same Borsh wRPC operations used by the vault runtime. Ask the node
/// for mature acceptance so shallow reorganizations do not finalize rows.
enum NodeTransactionAcceptance {
    struct Segment {
        let removed: [Data]
        let tip: Data?
        let matches: [Data: Data]
    }

    enum InvalidResponse: Error { case malformed }

    private struct Reader {
        var bytes: Data
        var offset = 0

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= bytes.count - offset else { throw InvalidResponse.malformed }
            defer { offset += count }
            return Data(bytes[offset..<(offset + count)])
        }

        mutating func number<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            T(littleEndianBytes: Array(try take(MemoryLayout<T>.size)), at: 0)
        }

        func envelope() throws -> Reader {
            var reader = self
            guard try reader.number(UInt8.self) == 1 else { throw InvalidResponse.malformed }
            let length = Int(try reader.number(UInt32.self))
            let body = try reader.take(length)
            guard reader.offset == bytes.count else { throw InvalidResponse.malformed }
            return Reader(bytes: body)
        }

        mutating func hashes() throws -> [Data] {
            let count = Int(try number(UInt32.self))
            guard count <= (bytes.count - offset) / 32 else { throw InvalidResponse.malformed }
            return try (0..<count).map { _ in try take(32) }
        }
    }

    private static func rpc(_ url: URL, operation: UInt8, payload: Data) async throws -> Data {
        let id = UInt64.random(in: 1...UInt64.max)
        var frame = Data([1])
        frame.appendLittleEndian(id)
        frame.append(operation)
        frame.appendLengthPrefixed(payload)
        let socket = URLSession.shared.webSocketTask(with: url)
        socket.maximumMessageSize = 8 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with: .goingAway, reason: nil) }
        return try await withTaskCancellationHandler {
            let timeout = Task {
                try await Task.sleep(for: .seconds(6))
                socket.cancel(with: .goingAway, reason: nil)
            }
            defer { timeout.cancel() }
            try await socket.send(.data(frame))
            guard case .data(let data) = try await socket.receive() else { throw InvalidResponse.malformed }
            var reader = Reader(bytes: data)
            guard try reader.number(UInt8.self) == 1,
                  try reader.number(UInt64.self) == id,
                  try reader.number(UInt8.self) == 0 else { throw InvalidResponse.malformed }
            switch try reader.number(UInt8.self) {
            case 0: break
            case 1:
                guard try reader.number(UInt8.self) == operation else { throw InvalidResponse.malformed }
            default: throw InvalidResponse.malformed
            }
            return try reader.take(data.count - reader.offset)
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    static func sink(_ url: URL) async throws -> Data {
        let response = try await rpc(url, operation: 120, payload: Data([1, 0]))
        var reader = try Reader(bytes: response).envelope()
        guard try reader.number(UInt16.self) == 1, reader.bytes.count == 34 else {
            throw InvalidResponse.malformed
        }
        return try reader.take(32)
    }

    static func segment(_ url: URL, from anchor: Data, matching ids: Set<Data>,
                        minimumConfirmations: UInt64) async throws -> Segment {
        var payload = Data([2, 0])
        payload.append(anchor)
        payload.append(contentsOf: [1, 1]) // Include accepted IDs and a minimum depth.
        payload.appendLittleEndian(minimumConfirmations)
        let response = try await rpc(url, operation: 128, payload: payload)
        return try decodeSegment(response, matching: ids)
    }

    static func decodeSegment(_ response: Data, matching ids: Set<Data>) throws -> Segment {
        var reader = try Reader(bytes: response).envelope()
        guard try reader.number(UInt16.self) == 1 else { throw InvalidResponse.malformed }
        let removed = try reader.hashes()
        let added = try reader.hashes()
        guard try reader.number(UInt32.self) == added.count else { throw InvalidResponse.malformed }
        var matches: [Data: Data] = [:]
        for block in added {
            guard try reader.take(32) == block else { throw InvalidResponse.malformed }
            for transaction in try reader.hashes() where ids.contains(transaction) {
                matches[transaction] = block
            }
        }
        guard reader.offset == reader.bytes.count else { throw InvalidResponse.malformed }
        return Segment(removed: removed, tip: added.last, matches: matches)
    }

    static func blueScore(_ url: URL, block: Data) async throws -> UInt64 {
        var payload = Data([1, 0])
        payload.append(block)
        payload.append(0) // Header only.
        let response = try await rpc(url, operation: 126, payload: payload)
        var reader = try Reader(bytes: response).envelope()
        guard try reader.number(UInt16.self) == 1 else { throw InvalidResponse.malformed }
        var body = Reader(bytes: try reader.take(Int(try reader.number(UInt32.self))))
        guard try body.number(UInt16.self) == 1 else { throw InvalidResponse.malformed }
        var header = Reader(bytes: try body.take(Int(try body.number(UInt32.self))))
        guard try header.number(UInt16.self) == 1, try header.take(32) == block else {
            throw InvalidResponse.malformed
        }
        _ = try header.take(2) // Block version.
        let levels = try header.number(UInt32.self)
        guard levels <= 256 else { throw InvalidResponse.malformed }
        for _ in 0..<levels { _ = try header.hashes() }
        _ = try header.take(96 + 8 + 4 + 8 + 8 + 24)
        return try header.number(UInt64.self)
    }
}
