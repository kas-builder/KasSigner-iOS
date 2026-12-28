import Foundation
import Combine
import Security

struct NotificationAddress: Identifiable, Codable, Equatable {
    var id = UUID()
    var address: String
    var label: String
    var network: String
    var enabled = true
    var accountID: String?
    var notificationName: String?

    var displayNotificationName: String {
        let name = NotificationMessageFormat.singleLine(notificationName ?? "")
        let fallback = NotificationMessageFormat.singleLine(label)
        return name.isEmpty ? (fallback.isEmpty ? "Address" : fallback) : name
    }
}

struct NotificationAccount: Identifiable, Codable, Equatable {
    var id: String
    var name: String
    var network: String
    var notificationName: String?
}

struct NotificationMessageFormat: Codable, Equatable {
    var title = "KasSigner-iOS"
    var decimalPlaces = 1
    var showTotalBalance = true

    static func singleLine(_ value: String) -> String {
        String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
    }

    func amount(_ sompi: Int64) -> String {
        let value = Decimal(sompi).magnitude / Decimal(100_000_000)
        let places = decimalPlaces == 0 ? 0 : 1
        let threshold = places == 0 ? Decimal(1) : Decimal(string: "0.1")!
        if value > 0 && value < threshold { return places == 0 ? "<1" : "<0.1" }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.decimalSeparator = "."
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = places
        formatter.roundingMode = .halfUp
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "0"
    }

    func body(name: String, changeSompi: Int64, balanceSompi: Int64, symbol: String = "KAS") -> String {
        var lines = ["\(Self.singleLine(name)) \(changeSompi < 0 ? "-" : "+")\(amount(changeSompi)) \(symbol)"]
        if showTotalBalance { lines.append("Total Balance: \(amount(balanceSompi)) \(symbol)") }
        return lines.joined(separator: "\n")
    }
}

struct NotificationConfiguration: Codable, Equatable {
    var backendURL = ""
    var ntfyServer = "https://ntfy.sh"
    var topic = ""
    var intervalSeconds = 180
    var incoming = true
    var outgoing = true
    var selfTransfers = false
    var enabled = false
    var addresses: [NotificationAddress] = []
    var accounts: [NotificationAccount] = []
    var individualAddressTracking: Bool? = true
    var messageFormat: NotificationMessageFormat?

    var hasValidDelivery: Bool {
        guard let url = URL(string: ntfyServer), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              topic.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { return false }
        return true
    }

    var effectiveMessageFormat: NotificationMessageFormat { messageFormat ?? NotificationMessageFormat() }

    func walletNotificationName(for address: NotificationAddress) -> String? {
        guard let identity = address.accountID,
              let account = accounts.first(where: { $0.id == identity }) else { return nil }
        let name = NotificationMessageFormat.singleLine(account.notificationName ?? "")
        return name.isEmpty ? nil : name
    }

    func notificationName(for address: NotificationAddress) -> String {
        let override = NotificationMessageFormat.singleLine(address.notificationName ?? "")
        return override.isEmpty ? (walletNotificationName(for: address) ?? address.displayNotificationName) : override
    }
}

/// Configuration is local until a backend explicitly acknowledges it.
@MainActor
final class NotificationSettings: ObservableObject {
    @Published private(set) var configuration = NotificationConfiguration()
    @Published private(set) var storageError: String?
    private let storage: ProtectedWalletStorage
    private var canSave = false
    private let fileName = "notification-settings.json"

    init(storage: ProtectedWalletStorage = .shared) {
        self.storage = storage
        reload()
    }

    func reload() {
        do {
            var loaded = try storage.loadIfPresent(NotificationConfiguration.self, fileName: fileName)
                ?? NotificationConfiguration()
            if loaded.individualAddressTracking != true {
                // Replace only the previous experimental automatic selections.
                loaded.addresses = []
                loaded.accounts = []
                loaded.individualAddressTracking = true
                try storage.saveVerified(loaded, fileName: fileName)
            }
            configuration = loaded
            canSave = true
            storageError = nil
        } catch {
            storageError = error.localizedDescription
            canSave = false
        }
    }

    func update(forceSave: Bool = false, _ change: (inout NotificationConfiguration) -> Void) {
        guard canSave else { return }
        var next = configuration
        change(&next)
        guard forceSave || next != configuration else { return }
        do {
            try storage.saveVerified(next, fileName: fileName)
            configuration = next
            storageError = nil
        } catch {
            storageError = error.localizedDescription
        }
    }

    func isTracking(address: String, network: String) -> Bool {
        configuration.addresses.contains {
            $0.address == address && $0.network == network && $0.enabled
        }
    }

    func setTracking(_ enabled: Bool, address: String, profile: WalletProfile, label: String) {
        guard !address.isEmpty else { return }
        if !enabled {
            if let entry = configuration.addresses.first(where: {
                $0.address == address && $0.network == profile.network
            }) {
                removeAddress(id: entry.id)
            }
            return
        }
        update { config in
            if let index = config.addresses.firstIndex(where: {
                $0.address == address && $0.network == profile.network
            }) {
                config.addresses[index].enabled = enabled
            } else if enabled {
                config.addresses.append(NotificationAddress(address: address, label: label,
                    network: profile.network, accountID: profile.stableIdentity))
            }
            if config.addresses.contains(where: { $0.accountID == profile.stableIdentity }),
               !config.accounts.contains(where: { $0.id == profile.stableIdentity }) {
                config.accounts.append(NotificationAccount(id: profile.stableIdentity,
                    name: profile.name, network: profile.network))
            }
        }
    }

    func setTracking(_ enabled: Bool, addressID: UUID) {
        if !enabled {
            removeAddress(id: addressID)
            return
        }
        update { config in
            if let index = config.addresses.firstIndex(where: { $0.id == addressID }) {
                config.addresses[index].enabled = true
            }
        }
    }

    @discardableResult
    func addExternalAddress(address: String, network: String, name: String) -> Bool {
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanedName = NotificationMessageFormat.singleLine(name)
        guard !normalized.isEmpty, !cleanedName.isEmpty, KaspaNetwork(rawValue: network) != nil,
              !configuration.addresses.contains(where: { $0.network == network && $0.address == normalized }) else { return false }
        let entry = NotificationAddress(address: normalized,
            label: cleanedName, network: network)
        update { $0.addresses.append(entry) }
        return configuration.addresses.contains { $0.id == entry.id }
    }

    func setWalletNotificationName(_ name: String, account: NotificationAccount) {
        update { config in
            let cleaned = NotificationMessageFormat.singleLine(name)
            if let index = config.accounts.firstIndex(where: { $0.id == account.id }) {
                config.accounts[index].notificationName = cleaned.isEmpty ? nil : cleaned
            } else {
                var updated = account
                updated.notificationName = cleaned.isEmpty ? nil : cleaned
                config.accounts.append(updated)
            }
        }
    }

    func setAllTracking(_ enabled: Bool, network: KaspaNetwork) {
        update { config in
            for index in config.addresses.indices where config.addresses[index].network == network.rawValue {
                config.addresses[index].enabled = enabled
            }
        }
    }

    func removeAllAddresses(network: KaspaNetwork) {
        update { config in
            config.addresses.removeAll { $0.network == network.rawValue }
            config.accounts.removeAll { account in
                account.network == network.rawValue
                    && NotificationMessageFormat.singleLine(account.notificationName ?? "").isEmpty
                    && !config.addresses.contains { $0.accountID == account.id }
            }
        }
    }

    func removeAddress(id: UUID) {
        update { config in
            config.addresses.removeAll { $0.id == id }
            config.accounts.removeAll { account in
                NotificationMessageFormat.singleLine(account.notificationName ?? "").isEmpty
                    && !config.addresses.contains { $0.accountID == account.id }
            }
        }
    }

}

enum NotificationAddressReadiness: Equatable {
    case ready, preparing, paused, pendingSync, monitoringOff, unpaired, unavailable

    var title: String {
        switch self {
        case .ready: "Ready"
        case .preparing: "Preparing"
        case .paused: "Paused"
        case .pendingSync: "Pending Sync"
        case .monitoringOff: "Monitoring Off"
        case .unpaired: "Not Connected"
        case .unavailable: "Unavailable"
        }
    }
}

struct NotificationDeliveryDestination: Codable, Equatable {
    let server: String
    let topic: String
}

struct NotificationBackendStatus: Decodable {
    struct Address: Decodable {
        let id: String
        let ready: Bool
    }
    struct Entry: Decodable, Identifiable {
        let time: Int
        let message: String
        var id: String { "\(time):\(message)" }
    }
    let service: String
    let version: Int
    let revision: Int
    let enabled: Bool
    let lastCheck: Int
    let nextCheck: Int
    let error: String?
    let pending: Int
    let logs: [Entry]
    let features: [String]?
    let addresses: [Address]?
    let deliveryError: String?
    let delivery: NotificationDeliveryDestination?

    var supportsMessageFormat: Bool {
        features?.contains("message-format") == true
            && features?.contains("compact-messages") == true
            && features?.contains("wallet-names") == true
    }
}

struct NotificationBackendPairingCode: Decodable {
    let service: String
    let url: String
    let token: String
}

private struct NotificationBackendFailure: Decodable { let error: String }

private final class NotificationSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

protocol NotificationBackendCredentialStore {
    func read() throws -> String
    func save(_ token: String) throws
    func remove() throws
}

private struct NotificationBackendKeychainCredentials: NotificationBackendCredentialStore {
    private let service = "org.kassigner.notifications.backend"
    func read() throws -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "backend",
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let token = String(data: data, encoding: .utf8) else {
            throw Self.failure("Connect using the setup code from your backend.")
        }
        return token
    }

    func save(_ token: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "backend"]
        let values: [String: Any] = [kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw Self.failure("Unable to save backend pairing. Unlock the device and retry.") }
    }

    func remove() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: "backend"]
        let result = SecItemDelete(query as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            throw Self.failure("Unable to clear backend pairing. Unlock the device and retry.")
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "KasSigner.Notifications", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@MainActor
final class NotificationBackendClient: ObservableObject {
    @Published private(set) var status: NotificationBackendStatus?
    @Published private(set) var error: String?
    @Published private(set) var busy = false
    @Published private(set) var lastSynchronized: Date?
    @Published private(set) var lastConnectionCheck: Date?
    @Published private(set) var synchronizedConfiguration: NotificationConfiguration?
    private var syncRequested = false
    private var forceSyncRequested = false
    private var connectionGeneration = UUID()
    private let credentials: NotificationBackendCredentialStore
    private let sessionConfiguration: URLSessionConfiguration
    private let delegate = NotificationSessionDelegate()
    private lazy var session = makeSession()

    init(credentials: NotificationBackendCredentialStore? = nil,
         sessionConfiguration: URLSessionConfiguration? = nil) {
        self.credentials = credentials ?? NotificationBackendKeychainCredentials()
        let config = sessionConfiguration ?? .ephemeral
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 30
        self.sessionConfiguration = config
    }

    private func makeSession() -> URLSession {
        URLSession(configuration: sessionConfiguration, delegate: delegate, delegateQueue: nil)
    }

    var isPaired: Bool { (try? credentials.read()) != nil }

    func readiness(for address: NotificationAddress, configuration: NotificationConfiguration) -> NotificationAddressReadiness {
        guard address.enabled else { return .paused }
        guard isPaired, !configuration.backendURL.isEmpty else { return .unpaired }
        guard synchronizedConfiguration?.backendURL == configuration.backendURL,
              synchronizedConfiguration?.addresses.contains(address) == true,
              synchronizedConfiguration?.enabled == configuration.enabled else { return .pendingSync }
        guard configuration.enabled else { return .monitoringOff }
        guard error == nil, let entries = status?.addresses else { return .unavailable }
        guard status?.enabled == true else { return .monitoringOff }
        return entries.first { $0.id.lowercased() == address.id.uuidString.lowercased() }?.ready == true
            ? .ready : .preparing
    }

    // Visible address screens briefly refresh status until registration completes.
    // No account discovery or wallet synchronization is triggered here.
    func refreshAddressReadiness(settings: NotificationSettings) async {
        guard isPaired else { return }
        while !Task.isCancelled {
            if lastConnectionCheck.map({ Date().timeIntervalSince($0) >= 3 }) ?? true {
                await perform("status", settings: settings)
            }
            guard !Task.isCancelled, error == nil,
                  settings.configuration.enabled,
                  settings.configuration.addresses.contains(where: {
                      $0.enabled && readiness(for: $0, configuration: settings.configuration) != .ready
                  }), status?.addresses != nil else { return }
            do { try await Task.sleep(for: .seconds(status?.error == nil ? 3 : 10)) } catch { return }
        }
    }

    @discardableResult
    func disconnect(settings: NotificationSettings) -> Bool {
        let previous = settings.configuration
        settings.update {
            $0.backendURL = ""
            $0.ntfyServer = NotificationConfiguration().ntfyServer
            $0.topic = ""
        }
        guard settings.storageError == nil else {
            let failure = settings.storageError
            // A verified write can fail after writing bytes; retain the old setup.
            settings.update(forceSave: true) { $0 = previous }
            error = settings.storageError ?? failure
            return false
        }
        do {
            try credentials.remove()
        } catch {
            settings.update(forceSave: true) { $0 = previous }
            self.error = Self.message(error)
            return false
        }
        // Canceled responses and queued syncs must not restore disconnected state.
        connectionGeneration = UUID()
        let previousSession = session
        session = makeSession()
        previousSession.invalidateAndCancel()
        syncRequested = false
        forceSyncRequested = false
        status = nil
        error = nil
        busy = false
        lastSynchronized = nil
        lastConnectionCheck = nil
        synchronizedConfiguration = nil
        return true
    }

    static func validatedURL(_ text: String) throws -> URL {
        guard let url = URL(string: text), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              url.scheme == "https" || (url.scheme == "http" && host.hasSuffix(".local")) else {
            throw failure("Use an HTTPS URL or a local http://hostname.local:8765 address.")
        }
        return url
    }

    static func decodePairingCode(_ code: String) throws -> NotificationBackendPairingCode {
        let pairing: NotificationBackendPairingCode
        do {
            pairing = try JSONDecoder().decode(NotificationBackendPairingCode.self, from: Data(code.utf8))
        } catch let error as DecodingError {
            throw decodingFailure(error, source: "Setup code")
        }
        guard pairing.service == "kassigner-notifications" else {
            throw failure("Setup code is for a different service. Copy the complete code printed by KasSigner-iOS backend setup.")
        }
        guard (32...256).contains(pairing.token.count) else {
            throw failure("Setup code has an invalid token. Copy the complete code printed below the backend QR.")
        }
        _ = try validatedURL(pairing.url)
        return pairing
    }

    static func normalizedScannedPairingCode(_ value: String) throws -> String {
        let text: String
        if value.hasPrefix("KSBIN:") {
            // The shared scanner can report QR byte-mode content via its binary fallback.
            let hex = String(value.dropFirst(6))
            guard !hex.isEmpty, hex.count <= 8192, hex.count.isMultiple(of: 2) else {
                throw failure("Invalid setup code.")
            }
            var bytes = Data()
            var index = hex.startIndex
            while index < hex.endIndex {
                let end = hex.index(index, offsetBy: 2)
                guard let byte = UInt8(hex[index..<end], radix: 16) else { throw failure("Invalid setup code.") }
                bytes.append(byte)
                index = end
            }
            guard let decoded = String(data: bytes, encoding: .utf8) else { throw failure("Invalid setup code.") }
            text = decoded
        } else {
            text = value
        }
        _ = try decodePairingCode(text)
        return text
    }

    func pair(code: String, settings: NotificationSettings) async {
        guard !busy else { return }
        guard settings.configuration.hasValidDelivery else {
            error = "Save an ntfy server and topic before connecting the backend."
            return
        }
        busy = true
        let generation = connectionGeneration
        defer { if generation == connectionGeneration { busy = false } }
        do {
            let pairing = try Self.decodePairingCode(code)
            let intendedDelivery = NotificationDeliveryDestination(
                server: settings.configuration.ntfyServer.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                topic: settings.configuration.topic)
            // Verify before replacing a working pairing.
            let checked: NotificationBackendStatus = try await request("v1/status", method: "GET",
                configuration: { var c = settings.configuration; c.backendURL = pairing.url; return c }(),
                overrideToken: pairing.token)
            guard generation == connectionGeneration else { return }
            guard settings.configuration.hasValidDelivery,
                  intendedDelivery == NotificationDeliveryDestination(
                    server: settings.configuration.ntfyServer.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
                    topic: settings.configuration.topic) else {
                throw Self.failure("Ntfy settings changed while connecting. Save the intended topic and connect again.")
            }
            if let delivery = checked.delivery, !delivery.topic.isEmpty,
               delivery != intendedDelivery {
                throw Self.failure("Ntfy settings do not match this backend. Enter its existing server and topic, save, then connect again.")
            }
            let previousURL = settings.configuration.backendURL
            // A saved URL can outlive its device-only credential after restore.
            let previousToken = try? credentials.read()
            try credentials.save(pairing.token)
            settings.update { $0.backendURL = pairing.url }
            if settings.storageError != nil || settings.configuration.backendURL != pairing.url {
                let message = settings.storageError ?? "Unable to save backend pairing."
                do {
                    if let previousToken { try credentials.save(previousToken) }
                    else { try credentials.remove() }
                } catch {
                    throw Self.failure("Unable to restore the previous pairing. Unlock the device and reconnect using its setup code.")
                }
                // A verified write may fail after writing bytes. Restore the old
                // URL on disk even when the in-memory value never changed.
                settings.update(forceSave: true) { $0.backendURL = previousURL }
                throw Self.failure(message)
            }
            status = checked
            lastConnectionCheck = Date()
            error = nil
            synchronizedConfiguration = nil
            lastSynchronized = nil
        } catch {
            guard generation == connectionGeneration else { return }
            self.error = Self.message(error)
        }
    }

    func perform(_ action: String, settings: NotificationSettings, force: Bool = false) async {
        guard !settings.configuration.backendURL.isEmpty else { return }
        guard isPaired else {
            error = "Connect using the setup code from your backend."
            return
        }
        guard !busy else {
            if action == "sync" {
                syncRequested = true
                forceSyncRequested = forceSyncRequested || force
            }
            return
        }
        if action == "test" {
            // Another paired device may have changed the server since our last sync.
            await perform("sync", settings: settings, force: true)
            guard error == nil, !busy,
                  synchronizedConfiguration == settings.configuration else { return }
        }
        let config = settings.configuration
        // Lifecycle, debounce, and queued callers may request the same settings.
        if action == "sync", !force, synchronizedConfiguration == config {
            if error != nil { await perform("status", settings: settings) }
            return
        }
        busy = true
        let generation = connectionGeneration
        defer {
            if generation == connectionGeneration {
                busy = false
                if syncRequested {
                    syncRequested = false
                    let force = forceSyncRequested
                    forceSyncRequested = false
                    Task { await perform("sync", settings: settings, force: force) }
                }
            }
        }
        do {
            let isSync = action == "sync" || action == "saveDelivery"
            var expectedDelivery: NotificationDeliveryDestination?
            if action == "saveDelivery" {
                let remote: NotificationBackendStatus = try await request("v1/status", method: "GET", configuration: config)
                guard generation == connectionGeneration else { return }
                guard remote.features?.contains("delivery-conflict-protection") == true,
                      let destination = remote.delivery else {
                    throw Self.failure("Update the backend using the setup command before changing delivery settings.")
                }
                expectedDelivery = destination
            }
            let endpoint = isSync ? "configuration" : action
            var body = isSync ? try JSONEncoder().encode(config) : nil
            if isSync, let expectedDelivery {
                var object = try JSONSerialization.jsonObject(with: body!) as! [String: Any]
                object["expectedDelivery"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(expectedDelivery))
                body = try JSONSerialization.data(withJSONObject: object)
            } else if action == "test" {
                let destination = NotificationDeliveryDestination(server: config.ntfyServer.trimmingCharacters(in: CharacterSet(charactersIn: "/")), topic: config.topic)
                body = try JSONSerialization.data(withJSONObject: ["expectedDelivery": ["server": destination.server, "topic": destination.topic]])
            }
            let response: NotificationBackendStatus = try await request("v1/\(endpoint)",
                method: isSync ? "PUT" : (action == "status" ? "GET" : "POST"),
                configuration: config, body: body)
            guard generation == connectionGeneration else { return }
            status = response
            lastConnectionCheck = Date()
            if isSync, !response.supportsMessageFormat {
                throw Self.failure("Update the backend using the setup command to apply notification settings.")
            }
            if let delivery = response.delivery,
               delivery.topic != config.topic || delivery.server != config.ntfyServer.trimmingCharacters(in: CharacterSet(charactersIn: "/")) {
                throw Self.failure("Backend delivery settings do not match. Open Backend and save the intended topic again.")
            }
            error = nil
            if isSync {
                synchronizedConfiguration = config
                lastSynchronized = Date()
            }
        } catch {
            guard generation == connectionGeneration, !Task.isCancelled else { return }
            self.error = Self.message(error)
        }
    }

    private func request<Value: Decodable>(_ path: String, method: String,
        configuration: NotificationConfiguration, body: Data? = nil, overrideToken: String? = nil) async throws -> Value {
        let base = try Self.validatedURL(configuration.backendURL)
        var request = URLRequest(url: base.appending(path: path))
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer \(try overrideToken ?? credentials.read())", forHTTPHeaderField: "Authorization")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count <= 1_000_000 else {
            throw Self.failure("Invalid backend response.")
        }
        guard http.statusCode == 200 else {
            let recovery: String
            switch http.statusCode {
            case 401: recovery = "Backend rejected the pairing token. Generate a current setup code on the server and pair again."
            case 404: recovery = "Backend endpoint not found (HTTP 404). Use the URL and port from the current setup code."
            case 300..<400: recovery = "Backend redirected the request (HTTP \(http.statusCode)). Pair using its final URL; authenticated redirects are disabled."
            default:
                recovery = "Backend returned HTTP \(http.statusCode). " +
                    ((try? JSONDecoder().decode(NotificationBackendFailure.self, from: data).error)
                        .map { $0.replacingOccurrences(of: "Open Delivery", with: "Open Backend") }
                     ?? "Check the notification service on the server and retry.")
            }
            throw Self.failure(recovery)
        }
        if let type = http.value(forHTTPHeaderField: "Content-Type"),
           type.lowercased().contains("text/html") {
            throw Self.failure("Backend returned HTML instead of JSON. Check the server URL and port; rerun backend setup.")
        }
        let result: Value
        do {
            result = try JSONDecoder().decode(Value.self, from: data)
        } catch let error as DecodingError {
            throw Self.decodingFailure(error, source: "Backend response")
        }
        if let status = result as? NotificationBackendStatus,
           status.service != "kassigner-notifications" || status.version != 1 {
            throw Self.failure("Unsupported backend service or version. Rerun the current backend setup command on the server.")
        }
        return result
    }

    private static func decodingFailure(_ error: DecodingError, source: String) -> NSError {
        let path: [CodingKey]
        let problem: String
        switch error {
        case .keyNotFound(let key, let context): path = context.codingPath + [key]; problem = "is missing"
        case .typeMismatch(_, let context): path = context.codingPath; problem = "has the wrong type"
        case .valueNotFound(_, let context): path = context.codingPath; problem = "is null"
        case .dataCorrupted(let context): path = context.codingPath; problem = "is invalid"
        @unknown default: path = []; problem = "is invalid"
        }
        // Report schema locations only, never payloads or decoder debug descriptions.
        let known = Set(["service", "url", "token", "version", "revision", "enabled", "lastCheck",
                         "nextCheck", "error", "pending", "logs", "time", "message", "features",
                         "addresses", "id", "ready", "deliveryError", "delivery", "server", "topic"])
        let location = path.map { key in
            key.intValue.map { "[\($0)]" } ?? (known.contains(key.stringValue) ? key.stringValue : "field")
        }.joined(separator: ".")
        let recovery = source == "Setup code"
            ? "Paste the complete JSON code printed below the QR, from { through }."
            : "Rerun the current backend setup command on the server."
        let rootProblem: String
        if case .dataCorrupted = error { rootProblem = "is not valid JSON" }
        else { rootProblem = "must be a JSON object with the required fields" }
        let detail = location.isEmpty ? rootProblem : "field \(location) \(problem)"
        return failure("\(source) \(detail). \(recovery)")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "KasSigner.Notifications", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func message(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cannotFindHost, .cannotConnectToHost, .notConnectedToInternet, .timedOut:
                return "Backend unreachable. Check the server address, network, and running service, then retry."
            default: return "Connection failed. Check the server URL and Local Network access in iOS Settings."
            }
        }
        if error is DecodingError { return "Backend data could not be decoded. Rerun backend setup and use its complete setup code." }
        return error.localizedDescription
    }
}

/// A self-contained installer from this app build; no unpublished download URLs.
enum NotificationBackendInstaller {
    static func command(bundle: Bundle = .main) throws -> String {
        guard let directory = bundle.resourceURL?.appending(path: "notification-backend"),
              FileManager.default.fileExists(atPath: directory.appending(path: "manage.sh").path) else {
            throw NSError(domain: "KasSigner.Notifications", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Backend setup files are unavailable. Rebuild the app and try again."])
        }
        return try command(directory: directory)
    }

    static func command(directory: URL) throws -> String {
        var files: [String: String] = [:]
        for name in ["server.py", "manage.sh"] {
            files[name] = try String(contentsOf: directory.appending(path: name), encoding: .utf8)
        }
        let payload = try JSONSerialization.data(withJSONObject: files, options: [.sortedKeys]).base64EncodedString()
        // The only interpolated content is base64; fixed filenames prevent path traversal.
        let script = "import base64,json,os,pathlib,subprocess,sys,tempfile;sys.platform==\"linux\" or sys.exit(\"Run this command on your Pi or Linux server.\");os.umask(0o077);files=json.loads(base64.b64decode(\"\(payload)\"));folder=pathlib.Path(tempfile.mkdtemp(prefix=\"kassigner-setup-\"));[(folder/name).write_text(files[name],encoding=\"utf-8\") for name in (\"server.py\",\"manage.sh\")];subprocess.run([\"bash\",str(folder/\"manage.sh\"),\"install\"],check=True)"
        return "python3 -c '\(script)'"
    }
}
