// macOS host checks with in-memory credentials and mocked HTTP. No real Keychain access.
import Foundation

enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }

final class MemoryBackendCredentials: NotificationBackendCredentialStore {
    var value: String? = "fixture-token-" + String(repeating: "x", count: 40)
    var failRemoval = false
    var failSaving = false
    var removalCount = 0
    func read() throws -> String {
        guard let value else { throw NSError(domain: "fixture", code: 1) }
        return value
    }
    func save(_ token: String) throws {
        if failSaving { throw NSError(domain: "fixture", code: 3) }
        value = token
    }
    func remove() throws {
        if failRemoval { throw NSError(domain: "fixture", code: 2) }
        removalCount += 1
        value = nil
    }
}

final class BackendStatusProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var count = 0
    private static var failNext = false
    private static var method = ""
    private static var statusBody: String?
    private static var httpStatus = 200
    static func setHTTPStatus(_ code: Int) { lock.lock(); httpStatus = code; lock.unlock() }
    static func setStatusBody(_ body: String?) { lock.lock(); statusBody = body; lock.unlock() }
    static var lastMethod: String { lock.lock(); defer { lock.unlock() }; return method }
    static func failNextRequest() { lock.lock(); failNext = true; lock.unlock() }
    static var requests: Int { lock.lock(); defer { lock.unlock() }; return count }
    private var work: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.count += 1
        let fails = Self.failNext; Self.failNext = false
        Self.method = request.httpMethod ?? "GET"
        let statusBody = Self.statusBody
        let httpStatus = Self.httpStatus
        Self.lock.unlock()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.work?.isCancelled == false else { return }
            let body = Data((statusBody ?? """
            {"service":"kassigner-notifications","version":1,"features":["message-format","compact-messages","wallet-names"],"revision":1,"enabled":false,"lastCheck":0,"nextCheck":0,"error":null,"pending":0,"logs":[]}
            """).utf8)
            let response = HTTPURLResponse(url: self.request.url!, statusCode: fails ? 503 : httpStatus,
                httpVersion: nil, headerFields: ["Content-Type":"application/json"])!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: body)
            self.client?.urlProtocolDidFinishLoading(self)
        }
        work = item
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1, execute: item)
    }
    override func stopLoading() { work?.cancel() }
}

final class PairingFailureFileManager: FileManager, @unchecked Sendable {
    var failBeforeWrite = false
    var failAfterWriteOnce = false
    override func createDirectory(at url: URL, withIntermediateDirectories flag: Bool,
                                  attributes: [FileAttributeKey: Any]? = nil) throws {
        if failBeforeWrite { throw CocoaError(.fileWriteNoPermission) }
        try super.createDirectory(at: url, withIntermediateDirectories: flag, attributes: attributes)
    }
    override func setAttributes(_ attributes: [FileAttributeKey: Any], ofItemAtPath path: String) throws {
        if failAfterWriteOnce, URL(fileURLWithPath: path).lastPathComponent == "notification-settings.json" {
            failAfterWriteOnce = false
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

@main struct NotificationDisconnectChecks {
    @MainActor static func pairingFailureChecks() async throws {
        for failure in 0..<5 {
            let manager = PairingFailureFileManager()
            let directory = FileManager.default.temporaryDirectory.appending(path: "pairing-rollback-\(UUID())")
            let storage = ProtectedWalletStorage(fileManager: manager, directoryURL: directory)
            let settings = NotificationSettings(storage: storage)
            let previousURL = failure == 3 ? "" : "http://old-fixture.local:8766"
            settings.update { $0.backendURL = previousURL; $0.topic = "fixture-topic" }
            let credentials = MemoryBackendCredentials()
            if failure == 3 || failure == 4 { credentials.value = nil }
            let previousToken = credentials.value
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [BackendStatusProtocol.self]
            let client = NotificationBackendClient(credentials: credentials, sessionConfiguration: session)
            let payload = try JSONSerialization.data(withJSONObject: ["service":"kassigner-notifications",
                "url":"http://new-fixture.local:8766", "token":"fixture-replacement-" + String(repeating:"z",count:40)])
            manager.failBeforeWrite = failure == 0 || failure == 3 || failure == 4
            manager.failAfterWriteOnce = failure == 1
            credentials.failSaving = failure == 2
            await client.pair(code: String(decoding: payload, as: UTF8.self), settings: settings)
            precondition(client.error != nil && settings.configuration.backendURL == previousURL)
            precondition(credentials.value == previousToken)
            manager.failBeforeWrite = false
            credentials.failSaving = false
            let reloaded = NotificationSettings(storage: storage)
            precondition(reloaded.storageError == nil && reloaded.configuration.backendURL == previousURL)
            await client.pair(code: String(decoding: payload, as: UTF8.self), settings: settings)
            precondition(client.error == nil && settings.configuration.backendURL == "http://new-fixture.local:8766")
        }
        print("Passed re-pairing rollback before/after file writes, credential-write failure, first-pair cleanup, missing-credential recovery, relaunch, and retry")
    }

    @MainActor static func precisePairingErrorChecks() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pairing-errors-\(UUID())")
        let settings = NotificationSettings(storage: ProtectedWalletStorage(directoryURL: directory))
        let credentials = MemoryBackendCredentials()
        let originalToken = credentials.value
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [BackendStatusProtocol.self]
        let client = NotificationBackendClient(credentials: credentials, sessionConfiguration: session)
        let beforeTopicGate = BackendStatusProtocol.requests
        await client.pair(code: "{}", settings: settings)
        precondition(client.error?.contains("Save an ntfy server and topic") == true)
        precondition(BackendStatusProtocol.requests == beforeTopicGate && credentials.value == originalToken)
        for (server, topic) in [("http://ntfy.sh", "fixture-topic"), ("https://ntfy.sh", "bad/topic"),
                                ("https://ntfy.sh", String(repeating: "x", count: 65))] {
            settings.update { $0.ntfyServer = server; $0.topic = topic }
            await client.pair(code: "{}", settings: settings)
            precondition(BackendStatusProtocol.requests == beforeTopicGate && !settings.configuration.hasValidDelivery)
        }
        settings.update { $0.ntfyServer = "https://ntfy.sh"; $0.topic = "fixture-topic" }
        precondition(settings.configuration.hasValidDelivery)
        let code = "{\"service\":\"kassigner-notifications\",\"url\":\"http://fixture.local:8766\",\"token\":\"" + String(repeating: "x", count: 40) + "\"}"
        let valid = "{\"service\":\"kassigner-notifications\",\"version\":1,\"revision\":0,\"enabled\":false,\"lastCheck\":0,\"nextCheck\":0,\"pending\":0,\"logs\":[]}"
        for (input, expected) in [("not-json-private-content", "Setup code is not valid JSON"),
                                  ("{}", "Setup code field service is missing"),
                                  ("[]", "Setup code must be a JSON object"),
                                  ("{\"service\":17}", "Setup code field service has the wrong type")] {
            let before = BackendStatusProtocol.requests
            await client.pair(code: input, settings: settings)
            precondition(client.error?.contains(expected) == true)
            precondition(BackendStatusProtocol.requests == before)
            precondition(client.error?.contains("private-content") == false)
        }
        for (body, expected) in [("<html>private-content</html>", "Backend response is not valid JSON"),
                                  ("{}", "Backend response field service is missing"),
                                  (valid.replacingOccurrences(of: "\"lastCheck\":0", with: "\"lastCheck\":null"), "Backend response field lastCheck is null"),
                                  (valid.replacingOccurrences(of: "\"pending\":0", with: "\"pending\":\"private-content\""), "Backend response field pending has the wrong type")] {
            BackendStatusProtocol.setStatusBody(body)
            await client.pair(code: code, settings: settings)
            precondition(client.error?.contains(expected) == true)
            precondition(client.error?.contains("private-content") == false)
            precondition(credentials.value == originalToken && settings.configuration.backendURL.isEmpty)
        }
        for (status, expected) in [(401, "rejected the pairing token"), (404, "endpoint not found"), (302, "redirected the request"), (503, "HTTP 503")] {
            BackendStatusProtocol.setHTTPStatus(status)
            await client.pair(code: code, settings: settings)
            precondition(client.error?.contains(expected) == true)
        }
        BackendStatusProtocol.setHTTPStatus(200)
        let mismatch = String(valid.dropLast()) + ",\"delivery\":{\"server\":\"https://ntfy.sh\",\"topic\":\"other-device-topic\"}}"
        BackendStatusProtocol.setStatusBody(mismatch)
        await client.pair(code: code, settings: settings)
        precondition(client.error?.contains("Ntfy settings do not match") == true)
        precondition(credentials.value == originalToken && settings.configuration.backendURL.isEmpty)
        let fresh = String(valid.dropLast()) + ",\"delivery\":{\"server\":\"https://ntfy.sh\",\"topic\":\"\"}}"
        BackendStatusProtocol.setStatusBody(fresh)
        await client.pair(code: code, settings: settings)
        precondition(client.error == nil, "Fresh backend must accept the locally saved topic")
        let matching = String(valid.dropLast()) + ",\"delivery\":{\"server\":\"https://ntfy.sh\",\"topic\":\"fixture-topic\"}}"
        BackendStatusProtocol.setStatusBody(matching)
        await client.pair(code: code, settings: settings)
        precondition(client.error == nil && settings.configuration.backendURL == "http://fixture.local:8766")
        BackendStatusProtocol.setStatusBody(nil)
        print("Passed precise setup/response field errors, HTTP recovery, credential preservation, payload redaction and successful retry")
    }

    @MainActor static func disconnectWriteFailureChecks() throws {
        for afterWrite in [false, true] {
            let manager = PairingFailureFileManager()
            let directory = FileManager.default.temporaryDirectory.appending(path: "disconnect-rollback-\(UUID())")
            let storage = ProtectedWalletStorage(fileManager: manager, directoryURL: directory)
            let settings = NotificationSettings(storage: storage)
            settings.update {
                $0.backendURL = "http://fixture.local:8766"
                $0.ntfyServer = "https://custom-ntfy.example"
                $0.topic = "saved-topic"
            }
            let previous = settings.configuration
            let credentials = MemoryBackendCredentials()
            let client = NotificationBackendClient(credentials: credentials)
            manager.failBeforeWrite = !afterWrite
            manager.failAfterWriteOnce = afterWrite
            precondition(!client.disconnect(settings: settings))
            precondition(settings.configuration == previous && credentials.removalCount == 0)
            manager.failBeforeWrite = false
            let restored = NotificationSettings(storage: storage)
            precondition(restored.configuration == previous, "Failed disconnect must retain setup on disk")
            precondition(client.disconnect(settings: settings))
            precondition(settings.configuration.topic.isEmpty && settings.configuration.backendURL.isEmpty)
            precondition(settings.configuration.ntfyServer == NotificationConfiguration().ntfyServer)
        }
        print("Passed complete connection reset, before/after-write rollback and successful retry")
    }

    @MainActor static func main() async throws {
        try disconnectWriteFailureChecks()
        try await precisePairingErrorChecks()
        try await pairingFailureChecks()
        let directory = FileManager.default.temporaryDirectory.appending(path: "backend-disconnect-\(UUID())")
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let settings = NotificationSettings(storage: storage)
        settings.update {
            $0.backendURL = "http://fixture.local:8766"
            $0.topic = "fixture-topic"
            $0.intervalSeconds = 300
            $0.addresses = [NotificationAddress(address: "fixture-address", label: "Receive 1", network: "testnet-10")]
        }
        precondition(settings.storageError == nil)
        let credentials = MemoryBackendCredentials()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BackendStatusProtocol.self]
        let client = NotificationBackendClient(credentials: credentials, sessionConfiguration: config)
        await client.perform("sync", settings: settings)
        precondition(client.status != nil && client.lastConnectionCheck != nil && client.lastSynchronized != nil)
        let address = settings.configuration.addresses[0]
        precondition(client.readiness(for: address, configuration: settings.configuration) == .monitoringOff)
        var paused = address; paused.enabled = false
        precondition(client.readiness(for: paused, configuration: settings.configuration) == .paused)
        settings.update { $0.enabled = true }
        precondition(client.readiness(for: address, configuration: settings.configuration) == .pendingSync)
        func readinessBody(_ ready: Bool) -> String {
            """
            {"service":"kassigner-notifications","version":1,"features":["message-format","compact-messages","wallet-names","address-readiness"],"revision":2,"enabled":true,"lastCheck":0,"nextCheck":0,"error":null,"pending":0,"logs":[],"addresses":[{"id":"\(address.id.uuidString)","ready":\(ready)}]}
            """
        }
        BackendStatusProtocol.setStatusBody(readinessBody(false))
        await client.perform("sync", settings: settings)
        precondition(client.readiness(for: address, configuration: settings.configuration) == .preparing)
        BackendStatusProtocol.setStatusBody(readinessBody(true))
        await client.perform("status", settings: settings)
        precondition(client.readiness(for: address, configuration: settings.configuration) == .ready)
        BackendStatusProtocol.setStatusBody(nil) // Older backends cannot claim readiness.
        await client.perform("status", settings: settings)
        precondition(client.readiness(for: address, configuration: settings.configuration) == .unavailable)
        settings.update { $0.enabled = false }
        await client.perform("sync", settings: settings)
        let synchronizedCount = BackendStatusProtocol.requests
        await client.perform("sync", settings: settings)
        await client.perform("sync", settings: settings)
        precondition(BackendStatusProtocol.requests == synchronizedCount)
        await client.perform("sync", settings: settings, force: true)
        precondition(BackendStatusProtocol.requests == synchronizedCount + 1)

        settings.update { $0.intervalSeconds = 301 }
        let firstSync = Task { await client.perform("sync", settings: settings) }
        while !client.busy { await Task.yield() }
        await client.perform("sync", settings: settings)
        await firstSync.value
        try await Task.sleep(for: .milliseconds(200))
        precondition(BackendStatusProtocol.requests == synchronizedCount + 2)

        settings.update { $0.intervalSeconds = 302 }
        let changedSync = Task { await client.perform("sync", settings: settings) }
        while !client.busy { await Task.yield() }
        settings.update { $0.intervalSeconds = 303 }
        await client.perform("sync", settings: settings)
        await changedSync.value
        let deadline = Date().addingTimeInterval(3)
        while client.synchronizedConfiguration != settings.configuration && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        precondition(client.synchronizedConfiguration == settings.configuration)
        precondition(BackendStatusProtocol.requests == synchronizedCount + 4)
        settings.update { $0.intervalSeconds = 300 }
        await client.perform("sync", settings: settings)
        BackendStatusProtocol.failNextRequest()
        await client.perform("sync", settings: settings, force: true)
        precondition(client.error != nil)
        await client.perform("sync", settings: settings)
        precondition(client.error == nil && BackendStatusProtocol.lastMethod == "GET")
        settings.update { $0.intervalSeconds = 304 }
        BackendStatusProtocol.failNextRequest()
        await client.perform("sync", settings: settings)
        precondition(client.error != nil && client.synchronizedConfiguration != settings.configuration)
        await client.perform("sync", settings: settings)
        precondition(client.error == nil && client.synchronizedConfiguration == settings.configuration)
        settings.update { $0.intervalSeconds = 300 }
        await client.perform("sync", settings: settings)
        // Explicit route edits require a backend that advertises conflict protection.
        let beforeLegacySave = BackendStatusProtocol.requests
        await client.perform("saveDelivery", settings: settings)
        precondition(BackendStatusProtocol.requests == beforeLegacySave + 1 && client.error != nil)
        BackendStatusProtocol.setStatusBody("""
        {"service":"kassigner-notifications","version":1,"features":["message-format","compact-messages","wallet-names","delivery-conflict-protection"],"delivery":{"server":"https://ntfy.sh","topic":"fixture-topic"},"revision":2,"enabled":false,"lastCheck":0,"nextCheck":0,"pending":0,"logs":[]}
        """)
        let beforeExplicitSave = BackendStatusProtocol.requests
        await client.perform("saveDelivery", settings: settings)
        precondition(BackendStatusProtocol.requests == beforeExplicitSave + 2)
        precondition(client.error == nil && BackendStatusProtocol.lastMethod == "PUT")
        BackendStatusProtocol.setStatusBody("""
        {"service":"kassigner-notifications","version":1,"features":["message-format","compact-messages","wallet-names","delivery-conflict-protection"],"delivery":{"server":"https://ntfy.sh","topic":"changed-by-another-device"},"revision":3,"enabled":false,"lastCheck":0,"nextCheck":0,"pending":0,"logs":[]}
        """)
        await client.perform("status", settings: settings)
        precondition(client.error != nil) // A successful GET must not hide a route mismatch.
        BackendStatusProtocol.setStatusBody(nil)
        let beforeTest = BackendStatusProtocol.requests
        await client.perform("test", settings: settings)
        precondition(BackendStatusProtocol.requests == beforeTest + 2)
        precondition(client.error == nil && BackendStatusProtocol.lastMethod == "POST")
        let beforeFailedTest = BackendStatusProtocol.requests
        BackendStatusProtocol.failNextRequest()
        await client.perform("test", settings: settings)
        precondition(BackendStatusProtocol.requests == beforeFailedTest + 1)
        precondition(client.error != nil && BackendStatusProtocol.lastMethod == "PUT")
        await client.perform("sync", settings: settings, force: true)
        let request = Task { await client.perform("status", settings: settings) }
        while !client.busy { await Task.yield() }
        await client.perform("sync", settings: settings) // Queue a sync behind the active status check.
        precondition(client.disconnect(settings: settings))
        await request.value
        try await Task.sleep(for: .milliseconds(200))
        precondition(!client.isPaired && !client.busy && client.status == nil && client.error == nil)
        precondition(client.lastConnectionCheck == nil && client.lastSynchronized == nil && client.synchronizedConfiguration == nil)
        precondition(settings.configuration.backendURL.isEmpty)
        precondition(settings.configuration.addresses.count == 1 && settings.configuration.topic.isEmpty)
        precondition(settings.configuration.ntfyServer == NotificationConfiguration().ntfyServer)
        precondition(settings.configuration.intervalSeconds == 300)
        let count = BackendStatusProtocol.requests
        await client.perform("sync", settings: settings)
        await client.perform("status", settings: settings)
        precondition(BackendStatusProtocol.requests == count && client.error == nil)
        let restored = NotificationSettings(storage: storage)
        precondition(restored.configuration.backendURL.isEmpty && restored.configuration.topic.isEmpty)
        precondition(restored.configuration.ntfyServer == NotificationConfiguration().ntfyServer)
        precondition(restored.configuration.addresses == settings.configuration.addresses)
        // Pairing again uses a fresh URLSession after the previous session was invalidated.
        let code = try JSONSerialization.data(withJSONObject: ["service":"kassigner-notifications",
            "url":"http://fixture.local:8766","token":"fixture-new-token-"+String(repeating:"y",count:40)])
        settings.update { $0.topic = "fixture-topic" }
        await client.pair(code: String(decoding: code, as: UTF8.self), settings: settings)
        precondition(client.error == nil && client.isPaired && client.status != nil)
        precondition(!settings.configuration.backendURL.isEmpty)
        settings.update { $0.ntfyServer = "https://custom-ntfy.example" }
        credentials.failRemoval = true
        let previous = settings.configuration
        precondition(!client.disconnect(settings: settings))
        precondition(client.isPaired && settings.configuration == previous && client.error != nil)
        credentials.failRemoval = false
        precondition(client.disconnect(settings: settings))
        precondition(client.disconnect(settings: settings)) // Safe to repeat.
        let unavailable = NotificationSettings(storage: ProtectedWalletStorage(directoryURL: directory,
            readData: { _ in throw CocoaError(.fileReadNoPermission) }))
        let otherCredentials = MemoryBackendCredentials()
        let other = NotificationBackendClient(credentials: otherCredentials)
        precondition(!other.disconnect(settings: unavailable))
        precondition(otherCredentials.removalCount == 0)
        print("Passed address readiness states/legacy compatibility, configuration deduplication, concurrent coalescing, changed-during-sync follow-up, forced sync, pairing removal, pending request/sync cancellation, state reset, preserved settings, relaunch, re-pairing, and failure recovery checks")
    }
}
