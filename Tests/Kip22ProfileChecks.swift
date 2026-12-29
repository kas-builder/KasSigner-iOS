// Host-only public fixtures; no simulator or user wallet storage.
import Foundation
import CryptoKit
enum KaspaNetwork: String { case testnet10 = "testnet-10" }
@main struct Kip22ProfileChecks {
    static func main() throws {
        let legacy = WalletProfile(name: "Standard", kpub: "public-fixture", network: "testnet-10", signingMode: .localTestnet)
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as! [String: Any]
        object.removeValue(forKey: "addressFormat")
        let restored = try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: object))
        precondition(restored.addressFormat == .standard && restored.stableIdentity == legacy.stableIdentity)
        let kip = WalletProfile(name: "KIP-22", kpub: legacy.kpub, network: legacy.network, signingMode: .localTestnet, addressFormat: .kip22)
        let roundtrip = try JSONDecoder().decode(WalletProfile.self, from: JSONEncoder().encode(kip))
        precondition(roundtrip == kip && roundtrip.isKip22Wallet && roundtrip.isLocalTestnetWallet)
        precondition(kip.stableIdentity != legacy.stableIdentity)
        let hardware = WalletProfile(name: "M5", kpub: kip.kpub, network: kip.network,
            signingMode: .external, addressFormat: .kip22)
        let restoredHardware = try JSONDecoder().decode(WalletProfile.self, from: JSONEncoder().encode(hardware))
        precondition(restoredHardware == hardware && !restoredHardware.isLocalTestnetWallet)
        let mainnetM5 = WalletProfile(name: "Mainnet M5", kpub: kip.kpub, network: "mainnet",
            signingMode: .external, addressFormat: .kip22)
        let restoredMainnet = try JSONDecoder().decode(WalletProfile.self, from: JSONEncoder().encode(mainnetM5))
        precondition(restoredMainnet == mainnetM5 && restoredMainnet.isMainnetKip22M5Wallet)
        for network in ["mainnet", "testnet-10"] {
            for format in WalletAddressFormat.allCases {
                let imported = WalletProfile(name: "Public account", kpub: "public-fixture",
                    network: network, signingMode: .external, addressFormat: format)
                let data = try JSONEncoder().encode(imported)
                let encoded = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                precondition(encoded?["addressFormat"] as? String == format.rawValue)
                let reopened = try JSONDecoder().decode(WalletProfile.self, from: data)
                precondition(reopened == imported && reopened.isKip22Wallet == (format == .kip22))
            }
        }
        for (network, mode) in [("mainnet", "localTestnet"), ("mainnet", "tangem"), ("testnet-10", "tangem")] {
            var invalid = try JSONSerialization.jsonObject(with: JSONEncoder().encode(kip)) as! [String: Any]
            invalid["network"] = network; invalid["signingMode"] = mode
            do {
                _ = try JSONDecoder().decode(WalletProfile.self, from: JSONSerialization.data(withJSONObject: invalid))
                fatalError("Unsupported KIP-22 account accepted")
            } catch {}
        }
        print("PASS: KIP-22 account persistence, legacy identity compatibility, format separation and unsupported signer/network rejection")
    }
}
