import Foundation
import class CoreNFC.NFCTagReaderSession
import TangemSdk

// Tangem account derivation, card verification and native signing. Network-bound to the selected account.
struct TangemProofAccount {
    static let accountPath = "m/44'/111111'/0'"
    let key: ExtendedPublicKey
    let network: KaspaNetwork

    init(text: String, network: KaspaNetwork) throws {
        let payload = try TangemProofCodec.accountPayload(text, testnet: network == .testnet10)
        let publicKey = Data(payload[45..<78])
        _ = try Secp256k1Key(with: publicKey)
        key = try ExtendedPublicKey(publicKey: publicKey, chainCode: Data(payload[13..<45]),
                                    depth: 3, parentFingerprint: Data(payload[5..<9]), childNumber: 0x80000000)
        self.network = network
        for index in 0...2 { _ = try child(UInt32(index)) }
    }

    init(cardAccount: ExtendedPublicKey, parent: ExtendedPublicKey, network: KaspaNetwork) throws {
        // The SDK returns derived keys without serialization metadata. Recover
        // the true parent fingerprint before serializing the account export.
        let parentKey = ExtendedPublicKey(publicKey: try Secp256k1Key(with: parent.publicKey).compress(), chainCode: parent.chainCode)
        let fingerprint = try parentKey.derivePublicKey(path: DerivationPath(nodes: [.nonHardened(0)])).parentFingerprint
        let key = try ExtendedPublicKey(publicKey: try Secp256k1Key(with: cardAccount.publicKey).compress(),
            chainCode: cardAccount.chainCode, depth: 3, parentFingerprint: fingerprint, childNumber: 0x80000000)
        try self.init(text: key.serialize(for: .mainnet), network: network)
    }

    func child(_ index: UInt32) throws -> ExtendedPublicKey {
        try key.derivePublicKey(path: DerivationPath(nodes: [.nonHardened(0), .nonHardened(index)]))
    }

    func address(chain: UInt32, index: UInt32) throws -> String {
        guard chain <= 1, index < 0x80000000 else { throw TangemProofError.message("Invalid address path.") }
        let child = try key.derivePublicKey(path: DerivationPath(nodes: [.nonHardened(chain), .nonHardened(index)]))
        return try TangemProofCodec.address(publicKey: child.publicKey, prefix: network.addressPrefix.dropLast().description)
    }

    func walletData(receiveCount: Int, changeCount: Int, canonicalKey: String) throws -> WalletImportResult {
        guard (0...10000).contains(receiveCount), (0...10000).contains(changeCount) else {
            throw TangemProofError.message("Address limit exceeded.")
        }
        return try WalletImportResult(kpub: canonicalKey,
            receiveAddresses: (0..<receiveCount).map { try address(chain: 0, index: UInt32($0)) },
            changeAddresses: (0..<changeCount).map { try address(chain: 1, index: UInt32($0)) })
    }

    static func verifyTestSignature(_ signature: Data, publicKey: Data, hash: Data) throws -> Bool {
        guard signature.count == 64, hash.count == 32 else { return false }
        return try Secp256k1Signature(with: signature).verify(with: publicKey, hash: hash)
    }

    func address(_ index: UInt32) throws -> String {
        try TangemProofCodec.address(publicKey: child(index).publicKey, prefix: network.addressPrefix.dropLast().description)
    }
}


struct TangemProofResult {
    let cardID: String
    let signaturesVerified: Bool
}

// Card operations only: derive and sign. Transaction broadcast is a separate app action.
private final class TangemProofTask: CardSessionRunnable {
    let account: TangemProofAccount
    let signChallenges: Bool

    init(account: TangemProofAccount, signChallenges: Bool) {
        self.account = account
        self.signChallenges = signChallenges
    }

    func run(in session: CardSession, completion: @escaping CompletionResult<TangemProofResult>) {
        Task {
            do {
                guard let card = session.environment.card,
                      card.settings.isHDWalletAllowed else {
                    throw TangemProofError.message("This card does not support HD wallets.")
                }
                let wallets = card.wallets.filter { $0.curve == .secp256k1 && $0.publicKey != nil }
                guard wallets.count == 1, let seedPublicKey = wallets.first?.publicKey else {
                    throw TangemProofError.message("Expected one existing secp256k1 wallet on the card.")
                }
                let accountPath = try DerivationPath(rawPath: TangemProofAccount.accountPath)
                let paths = try (0...2).map { try DerivationPath(rawPath: TangemProofAccount.accountPath + "/0/\($0)") }
                let derived = try await DeriveWalletPublicKeysTask(walletPublicKey: seedPublicKey,
                                                                  derivationPaths: [accountPath] + paths).run(in: session)
                guard let cardAccount = derived[accountPath],
                      try Secp256k1Key(with: cardAccount.publicKey).compress() == account.key.publicKey,
                      cardAccount.chainCode == account.key.chainCode else {
                    throw TangemProofError.message("The card does not match this account xpub.")
                }
                // Check address zero as an anchor, plus the two experimental children.
                for i in 0...2 {
                    let expected = try account.child(UInt32(i))
                    guard let actual = derived[paths[i]],
                          try Secp256k1Key(with: actual.publicKey).compress() == expected.publicKey,
                          actual.chainCode == expected.chainCode else {
                        throw TangemProofError.message("Derived address #\(i + 1) did not match the card.")
                    }
                }
                if signChallenges {
                    for i in 1...2 {
                        let key = try account.child(UInt32(i)).publicKey
                        let hash = try TangemProofCodec.challenge(publicKey: key, path: paths[i].rawPath)
                        let response = try await SignHashesCommand(hashes: [hash], walletPublicKey: seedPublicKey,
                                                                  derivationPath: paths[i]).run(in: session)
                        guard response.signatures.count == 1,
                              try TangemProofAccount.verifyTestSignature(response.signatures[0], publicKey: key, hash: hash) else {
                            throw TangemProofError.message("Signature verification failed at \(paths[i].rawPath).")
                        }
                    }
                }
                completion(.success(TangemProofResult(cardID: card.cardId, signaturesVerified: signChallenges)))
            } catch let error as TangemSdkError {
                completion(.failure(error))
            } catch {
                completion(.failure(.cryptoUtilsError(error.localizedDescription)))
            }
        }
    }
}

private struct TangemCardAccountResult {
    let publicExport: String
    let proof: TangemProofResult
}

private final class TangemCardAccountTask: CardSessionRunnable {
    let network: KaspaNetwork
    init(network: KaspaNetwork) { self.network = network }
    func run(in session: CardSession, completion: @escaping CompletionResult<TangemCardAccountResult>) {
        Task {
            do {
                guard let card = session.environment.card, card.settings.isHDWalletAllowed else {
                    throw TangemProofError.message("This card does not support HD wallets.")
                }
                let wallets = card.wallets.filter { $0.curve == .secp256k1 && $0.publicKey != nil }
                guard wallets.count == 1, let seed = wallets.first?.publicKey else {
                    throw TangemProofError.message("Expected one existing secp256k1 wallet on the card.")
                }
                let accountPath = try DerivationPath(rawPath: TangemProofAccount.accountPath)
                let parentPath = try DerivationPath(rawPath: "m/44'/111111'")
                let derived = try await DeriveWalletPublicKeysTask(walletPublicKey: seed,
                    derivationPaths: [parentPath, accountPath]).run(in: session)
                guard let accountKey = derived[accountPath], let parentKey = derived[parentPath] else {
                    throw TangemProofError.message("Unable to read the Kaspa account from this card.")
                }
                let account = try TangemProofAccount(cardAccount: accountKey, parent: parentKey, network: network)
                let proof = try await TangemProofTask(account: account, signChallenges: true).run(in: session)
                completion(.success(TangemCardAccountResult(publicExport: try account.key.serialize(for: .mainnet), proof: proof)))
            } catch let error as TangemSdkError { completion(.failure(error)) }
            catch { completion(.failure(.cryptoUtilsError(error.localizedDescription))) }
        }
    }
}

private final class TangemNormalSendTask: CardSessionRunnable {
    let account: TangemProofAccount
    let plan: TangemNormalSendPlan
    init(account: TangemProofAccount, plan: TangemNormalSendPlan) { self.account = account; self.plan = plan }

    func run(in session: CardSession, completion: @escaping CompletionResult<[String]>) {
        Task {
            do {
                guard let card = session.environment.card, card.settings.isHDWalletAllowed else {
                    throw TangemProofError.message("This card does not support HD wallets.")
                }
                let wallets = card.wallets.filter { $0.curve == .secp256k1 && $0.publicKey != nil }
                guard wallets.count == 1, let seed = wallets.first?.publicKey else {
                    throw TangemProofError.message("Expected one existing secp256k1 wallet on the card.")
                }
                let accountPath = try DerivationPath(rawPath: TangemProofAccount.accountPath)
                let paths = try plan.paths.map { try DerivationPath(rawPath: $0.rawPath) }
                let derived = try await DeriveWalletPublicKeysTask(walletPublicKey: seed,
                    derivationPaths: [accountPath] + paths).run(in: session)
                guard let cardAccount = derived[accountPath],
                      try Secp256k1Key(with: cardAccount.publicKey).compress() == account.key.publicKey,
                      cardAccount.chainCode == account.key.chainCode else {
                    throw TangemProofError.message("The card does not match this account.")
                }
                var signatures = Array(repeating: "", count: plan.paths.count)
                // The SDK supports up to ten hashes per command; this flow has at most eight inputs.
                let groups = Dictionary(grouping: plan.paths.indices, by: { plan.paths[$0].rawPath })
                    .values.sorted { $0[0] < $1[0] }
                for indices in groups {
                    let i = indices[0]
                    let path = plan.paths[i]
                    let child = try account.key.derivePublicKey(path: DerivationPath(nodes: [.nonHardened(path.chain), .nonHardened(path.index)]))
                    guard let actual = derived[paths[i]],
                          try Secp256k1Key(with: actual.publicKey).compress() == child.publicKey,
                          actual.chainCode == child.chainCode else {
                        throw TangemProofError.message("A signing key does not match its Tangem path.")
                    }
                    let hashes = try indices.map { try plan.paths[$0].digest() }
                    let signed = try await SignHashesCommand(hashes: hashes, walletPublicKey: seed, derivationPath: paths[i]).run(in: session)
                    guard signed.signatures.count == indices.count else {
                        throw TangemProofError.message("Tangem signature count mismatch.")
                    }
                    for (offset, inputIndex) in indices.enumerated() {
                        let signature = signed.signatures[offset]
                        guard try TangemProofAccount.verifyTestSignature(signature, publicKey: child.publicKey, hash: hashes[offset]) else {
                            throw TangemProofError.message("Tangem signature verification failed.")
                        }
                        signatures[inputIndex] = signature.map { String(format: "%02x", $0) }.joined()
                    }
                }
                completion(.success(signatures))
            } catch let error as TangemSdkError { completion(.failure(error)) }
            catch { completion(.failure(.cryptoUtilsError(error.localizedDescription))) }
        }
    }
}

@MainActor
enum TangemAccountSetup {
    static func sign(plan: TangemNormalSendPlan, profile: WalletProfile, wire: String) async throws -> [String] {
        try plan.validate(profile: profile, wire: wire)
        guard NFCTagReaderSession.readingAvailable else { throw TangemProofError.message("NFC requires a supported iPhone.") }
        guard let network = KaspaNetwork(rawValue: profile.network) else { throw TangemProofError.message("Unsupported Tangem network.") }
        let account = try TangemProofAccount(text: profile.kpub, network: network)
        var config = Config()
        config.logConfig = .custom(logLevel: [], loggers: [])
        config.accessCodeRequestPolicy = .alwaysWithBiometrics
        config.usesPasswordManager = false
        let sdk = TangemSdk(config: config)
        return try await sdk.startSession(with: TangemNormalSendTask(account: account, plan: plan), cardId: profile.tangem?.cardID)
    }

    static func canonicalKey(_ text: String, network: KaspaNetwork = .testnet10) throws -> String {
        var raw = try TangemProofCodec.accountPayload(text, testnet: true)
        raw.replaceSubrange(0..<4, with: [0x03, 0x8f, 0x33, 0x2e])
        let transport = ([UInt8(1)] + raw).map { String(format: "%02x", $0) }.joined()
        let canonical = try KpubQRPayload.canonicalKpub(from: transport)
        if network == .testnet10 { return try KpubQRPayload.canonicalTestnetKpub(canonical) }
        return canonical
    }

    static func importAccount(name: String, network: KaspaNetwork) async throws -> WalletProfile {
        guard NFCTagReaderSession.readingAvailable else { throw TangemProofError.message("NFC requires a supported iPhone.") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TangemProofError.message("Enter an account name.")
        }
        var config = Config()
        config.logConfig = .custom(logLevel: [], loggers: [])
        config.accessCodeRequestPolicy = .alwaysWithBiometrics
        config.usesPasswordManager = false
        let sdk = TangemSdk(config: config)
        let scanned = try await sdk.startSession(with: TangemCardAccountTask(network: network))
        let checked = scanned.proof
        let account = try TangemProofAccount(text: scanned.publicExport, network: network)
        let key = try canonicalKey(scanned.publicExport, network: network)
        let addresses = try account.walletData(receiveCount: 20, changeCount: 20, canonicalKey: key)
        guard checked.signaturesVerified else { throw TangemProofError.message("Card verification failed.") }
        return WalletProfile(name: name, kpub: key, network: network.rawValue,
            receiveAddresses: addresses.receiveAddresses, changeAddresses: addresses.changeAddresses,
            requiresInitialDiscovery: true, requiresInitialHistorySync: true, signingMode: .tangem,
            tangem: TangemAccountDescriptor(cardID: checked.cardID, accountPath: TangemProofAccount.accountPath))
    }
}
