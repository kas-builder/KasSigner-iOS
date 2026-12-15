import Foundation
import TangemSdk

struct TangemNormalSendPlan: Decodable {
    struct Path: Decodable {
        let chain: UInt32
        let index: UInt32
        let public_key: String
        let hash: String

        var rawPath: String { TangemProofAccount.accountPath + "/\(chain)/\(index)" }
        func digest() throws -> Data {
            guard hash.count == 64 else { throw TangemProofError.message("Invalid Tangem signing hash.") }
            var bytes = [UInt8]()
            let characters = Array(hash)
            for i in stride(from: 0, to: characters.count, by: 2) {
                guard let byte = UInt8(String(characters[i...i+1]), radix: 16) else {
                    throw TangemProofError.message("Invalid Tangem signing hash.")
                }
                bytes.append(byte)
            }
            return Data(bytes)
        }
    }
    let network: String
    let wire: String
    let wallet: WalletImportResult
    let inputs: [WalletUTXO]
    let paths: [Path]
    let fee: UInt64
    let transaction_id: String

    func validate(profile: WalletProfile, wire: String) throws {
        guard let selectedNetwork = KaspaNetwork(rawValue: profile.network), profile.isTangemWallet,
              profile.tangem?.accountPath == TangemProofAccount.accountPath,
              profile.tangem?.cardID.isEmpty == false,
              network == selectedNetwork.rawValue, self.wire == wire, wallet.kpub == profile.kpub,
              (1...8).contains(inputs.count), inputs.count == paths.count,
              Set(inputs.map { $0.id.lowercased() }).count == inputs.count,
              transaction_id.count == 64, transaction_id.allSatisfy(\.isHexDigit) else {
            throw TangemProofError.message("Tangem signing plan does not match this account.")
        }
        let account = try TangemProofAccount(text: profile.kpub, network: selectedNetwork)
        for (input, path) in zip(inputs, paths) {
            guard path.chain <= 1, path.index < 10000, input.covenantID == nil,
                  input.derivationChain == (path.chain == 0 ? "receive" : "change"), input.derivationIndex == path.index else {
                throw TangemProofError.message("Invalid Tangem input path.")
            }
            let child = try account.key.derivePublicKey(path: DerivationPath(nodes: [.nonHardened(path.chain), .nonHardened(path.index)]))
            guard child.publicKey.map({ String(format: "%02x", $0) }).joined() == path.public_key,
                  input.scriptPublicKey == [0x21] + child.publicKey + [0xab] else {
                throw TangemProofError.message("Input does not match its Tangem key.")
            }
            _ = try path.digest()
        }
    }
}


struct TangemSubmissionCheckpoint: Codable {
    struct Recipient: Codable {
        let address: String
        let amount: UInt64
    }
    let accountIdentity: String
    let network: String
    let transactionID: String
    let planJSON: String
    let signatures: [String]
    let anchor: String
    let outpoints: [String]
    let destination: String
    let amount: UInt64
    let fee: UInt64
    let changeIndices: [Int]
    var recipients: [Recipient] = []
    var acknowledged = false
}

@MainActor
enum TangemSubmissionStore {
    private static let fileName = "tangem-submissions-v1.json"

    static func pending(profile: WalletProfile, outpoints: [String], storage: ProtectedWalletStorage = .shared) throws -> TangemSubmissionCheckpoint? {
        let selected = Set(outpoints.map { $0.lowercased() })
        return try storage.loadIfPresent([TangemSubmissionCheckpoint].self, fileName: fileName)?.last {
            !$0.acknowledged && $0.accountIdentity == profile.stableIdentity && $0.network == profile.network
                && !Set($0.outpoints.map { $0.lowercased() }).isDisjoint(with: selected)
        }
    }

    static func save(_ checkpoint: TangemSubmissionCheckpoint, storage: ProtectedWalletStorage = .shared) throws {
        var records = try storage.loadIfPresent([TangemSubmissionCheckpoint].self, fileName: fileName) ?? []
        records.removeAll { $0.acknowledged || ($0.accountIdentity == checkpoint.accountIdentity && $0.transactionID == checkpoint.transactionID) }
        records.append(checkpoint)
        try storage.saveVerified(records, fileName: fileName)
    }

    static func acknowledge(_ checkpoint: TangemSubmissionCheckpoint, storage: ProtectedWalletStorage = .shared) throws {
        var completed = checkpoint
        completed.acknowledged = true
        try save(completed, storage: storage)
    }
}
