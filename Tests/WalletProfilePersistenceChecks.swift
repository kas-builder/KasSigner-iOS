// macOS host check; no simulator, card, secrets, or network.
import Foundation
// WalletProfile only needs this network identifier in this standalone check.
enum KaspaNetwork: String { case testnet10 = "testnet-10" }
@main struct WalletProfilePersistenceChecks {
    static func main() throws {
        let descriptor = TangemAccountDescriptor(cardID: "synthetic-card", accountPath: "m/44'/111111'/0'")
        let profile = WalletProfile(name: "Tangem", kpub: "public-synthetic-key", network: "testnet-10",
            receiveAddresses: ["receive"], changeAddresses: ["change"], signingMode: .tangem, tangem: descriptor)
        let encoded = try JSONEncoder().encode(profile)
        let restored = try JSONDecoder().decode(WalletProfile.self, from: encoded)
        precondition(restored == profile && restored.isTangemWallet && !restored.isLocalTestnetWallet)
        precondition(restored.tangem == descriptor)
        for mode in [WalletSigningMode.external, .localTestnet] {
            let old = WalletProfile(name: "Existing", kpub: "existing", network: "testnet-10", signingMode: mode)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String:Any]
            object.removeValue(forKey: "tangem")
            let decoded = try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: object))
            precondition(decoded.signingMode == mode && !decoded.isTangemWallet && decoded.tangem == nil)
        }
        print("Passed Tangem metadata round-trip and existing M5/hot-wallet compatibility checks")
    }
}
