import Foundation
import CryptoKit

enum WalletSigningMode: String, Codable {
    case external
    case localTestnet
    case tangem
}

enum WalletAddressFormat: String, Codable, CaseIterable, Identifiable {
    case standard
    case kip22
    var id: String { rawValue }
    var title: String { self == .standard ? "Standard" : "KIP-22 (Experimental)" }
}

struct TangemAccountDescriptor: Codable, Equatable {
    let cardID: String
    let accountPath: String
}

struct WalletProfile: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    let kpub: String
    let network: String
    let addressFormat: WalletAddressFormat
    var isKip22Wallet: Bool { addressFormat == .kip22 }
    var isMainnetKip22M5Wallet: Bool {
        isKip22Wallet && network == "mainnet" && signingMode == .external
    }
    let signingMode: WalletSigningMode
    var tangem: TangemAccountDescriptor?

    var isTangemWallet: Bool { signingMode == .tangem }

    var isLocalTestnetWallet: Bool {
        network == KaspaNetwork.testnet10.rawValue && signingMode == .localTestnet
    }
    let importedAt: Date
    var receiveAddresses: [String]
    var changeAddresses: [String]
    var nextReceiveIndex: Int
    var nextChangeIndex: Int
    var earliestFreshReceiveIndex: Int?
    var lastHistoricalDiscoveryAt: Date?
    var requiresInitialDiscovery: Bool
    var requiresInitialHistorySync: Bool
    var requiresTestnetVaultRecovery: Bool

    /// Stable across imports and renames. Keep this encoding compatible with
    /// existing protected-vault fingerprints; kpubs are case-sensitive.
    /// This identifies an account, but does not authenticate ownership.
    var stableIdentity: String {
        let identity = (isKip22Wallet ? "kip22:" : "") + "\(network.lowercased()):\(kpub)"
        return SHA256.hash(data: Data(identity.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    init(
        id: UUID = UUID(),
        name: String,
        kpub: String,
        network: String = "mainnet",
        importedAt: Date = Date(),
        receiveAddresses: [String] = [],
        changeAddresses: [String] = [],
        nextReceiveIndex: Int = 0,
        nextChangeIndex: Int = 0,
        earliestFreshReceiveIndex: Int? = nil,
        lastHistoricalDiscoveryAt: Date? = nil,
        requiresInitialDiscovery: Bool = false,
        requiresInitialHistorySync: Bool = false,
        requiresTestnetVaultRecovery: Bool = false,
        signingMode: WalletSigningMode? = nil,
        tangem: TangemAccountDescriptor? = nil,
        addressFormat: WalletAddressFormat = .standard
    ) {
        self.addressFormat = addressFormat
        self.id = id
        self.tangem = tangem
        self.name = name
        self.kpub = kpub
        self.network = network
        self.signingMode = signingMode ?? (network == KaspaNetwork.testnet10.rawValue ? .localTestnet : .external)
        self.importedAt = importedAt
        self.receiveAddresses = receiveAddresses
        self.changeAddresses = changeAddresses
        self.nextReceiveIndex = max(0, nextReceiveIndex)
        self.nextChangeIndex = max(0, nextChangeIndex)
        self.earliestFreshReceiveIndex = earliestFreshReceiveIndex.map { max(0, $0) }
        self.lastHistoricalDiscoveryAt = lastHistoricalDiscoveryAt
        self.requiresInitialDiscovery = requiresInitialDiscovery
        self.requiresInitialHistorySync = requiresInitialHistorySync
        self.requiresTestnetVaultRecovery = requiresTestnetVaultRecovery
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case kpub
        case network
        case addressFormat
        case signingMode
        case tangem
        case importedAt
        case receiveAddresses
        case changeAddresses
        case nextReceiveIndex
        case nextChangeIndex
        case earliestFreshReceiveIndex
        case lastHistoricalDiscoveryAt
        case requiresInitialDiscovery
        case requiresInitialHistorySync
        case requiresTestnetVaultRecovery
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kpub = try container.decode(String.self, forKey: .kpub)
        network = try container.decode(String.self, forKey: .network)
        signingMode = try container.decodeIfPresent(WalletSigningMode.self, forKey: .signingMode)
            ?? (network == KaspaNetwork.testnet10.rawValue ? .localTestnet : .external)
        addressFormat = try container.decodeIfPresent(WalletAddressFormat.self, forKey: .addressFormat) ?? .standard
        guard addressFormat == .standard || (network == "mainnet" && signingMode == .external)
            || (network == "testnet-10" && (signingMode == .localTestnet || signingMode == .external)) else {
            throw DecodingError.dataCorruptedError(forKey: .addressFormat, in: container, debugDescription: "Unsupported KIP-22 signing configuration")
        }
        tangem = try container.decodeIfPresent(TangemAccountDescriptor.self, forKey: .tangem)
        importedAt = try container.decode(Date.self, forKey: .importedAt)
        receiveAddresses = try container.decode([String].self, forKey: .receiveAddresses)
        changeAddresses = try container.decode([String].self, forKey: .changeAddresses)
        nextReceiveIndex = max(
            0,
            try container.decodeIfPresent(Int.self, forKey: .nextReceiveIndex) ?? 0
        )
        nextChangeIndex = max(
            0,
            try container.decodeIfPresent(Int.self, forKey: .nextChangeIndex) ?? 0
        )
        earliestFreshReceiveIndex = try container.decodeIfPresent(
            Int.self,
            forKey: .earliestFreshReceiveIndex
        ).map { max(0, $0) }
        lastHistoricalDiscoveryAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastHistoricalDiscoveryAt
        )
        requiresInitialDiscovery = try container.decodeIfPresent(
            Bool.self,
            forKey: .requiresInitialDiscovery
        ) ?? false
        requiresInitialHistorySync = try container.decodeIfPresent(
            Bool.self,
            forKey: .requiresInitialHistorySync
        ) ?? false
        requiresTestnetVaultRecovery = try container.decodeIfPresent(
            Bool.self, forKey: .requiresTestnetVaultRecovery
        ) ?? false
    }
}
