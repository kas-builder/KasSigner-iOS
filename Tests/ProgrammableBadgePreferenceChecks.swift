// Host-only checks of production preferences and protected persistence.
import Foundation

@main struct ProgrammableBadgePreferenceChecks {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "badge-preferences-\(UUID())")
        let defaults = UserDefaults(suiteName: "BadgePreferences.\(UUID())")!
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let main = WalletProfile(name: "Main", kpub: "fixture-shared")
        let test = WalletProfile(name: "Test", kpub: main.kpub, network: "testnet-10")
        let prefs = AppPreferences(defaults: defaults, storage: storage)
        prefs.migrateExistingWallets([])
        prefs.activate(main)
        precondition(prefs.showsProgrammableUTXOBadge && prefs.openToFreshAddress)
        prefs.openToFreshAddress = false
        prefs.showsProgrammableUTXOBadge = false
        precondition(prefs.persistenceAlert == nil)
        prefs.activate(test)
        precondition(prefs.showsProgrammableUTXOBadge && prefs.openToFreshAddress)
        prefs.activate(main)
        precondition(!prefs.showsProgrammableUTXOBadge && !prefs.openToFreshAddress)
        let restored = AppPreferences(defaults: defaults, storage: storage)
        restored.activate(WalletProfile(name: "Reimported", kpub: main.kpub))
        precondition(!restored.showsProgrammableUTXOBadge && !restored.openToFreshAddress)
        restored.activate(test)
        precondition(restored.showsProgrammableUTXOBadge)

        // A record from before this setting existed must keep its other values
        // and default the badge to on rather than failing to decode.
        let file = directory.appending(path: "wallet-preferences-v1.json")
        var document = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var wallets = document["wallets"] as! [String: Any]
        var account = wallets[main.stableIdentity] as! [String: Any]
        var settings = account["preferences"] as! [String: Any]
        settings.removeValue(forKey: "showsProgrammableUTXOBadge")
        settings.removeValue(forKey: "openToFreshAddress")
        account["preferences"] = settings
        wallets[main.stableIdentity] = account
        document["wallets"] = wallets
        try JSONSerialization.data(withJSONObject: document).write(to: file, options: .atomic)
        let legacy = AppPreferences(defaults: defaults, storage: storage)
        legacy.activate(main)
        precondition(legacy.persistenceAlert == nil && legacy.showsProgrammableUTXOBadge && legacy.openToFreshAddress)
        print("Passed default-on badges, independent network/account settings, wallet switching, relaunch/reimport persistence, and legacy-record decoding")
    }
}
