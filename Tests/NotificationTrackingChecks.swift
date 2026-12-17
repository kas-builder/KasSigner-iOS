// Compile on the macOS host with the production notification model, WalletProfile,
// and ProtectedWalletStorage extracted verbatim from WalletStore.swift. No simulator.
import Foundation

enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }

@main struct NotificationTrackingChecks {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "notification-tracking-\(UUID())")
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let settings = NotificationSettings(storage: storage)
        let profile = WalletProfile(name: "Test Wallet", kpub: "synthetic-public-key", network: "testnet-10",
            receiveAddresses: ["receive-1", "receive-2"], changeAddresses: ["change-1"])
        precondition(settings.configuration.addresses.isEmpty)
        settings.setTracking(true, address: "receive-1", profile: profile, label: "Receive 1")
        precondition(settings.storageError == nil, settings.storageError ?? "")
        precondition(settings.isTracking(address: "receive-1", network: "testnet-10"))
        precondition(!settings.isTracking(address: "receive-2", network: "testnet-10"))
        precondition(!settings.isTracking(address: "receive-1", network: "mainnet"))
        let id = settings.configuration.addresses[0].id
        settings.setTracking(true, address: "receive-1", profile: profile, label: "Receive 1")
        precondition(settings.configuration.addresses.count == 1)
        settings.setTracking(false, address: "receive-1", profile: profile, label: "Receive 1")
        precondition(!settings.isTracking(address: "receive-1", network: "testnet-10"))
        precondition(settings.configuration.addresses.count == 1)
        settings.setTracking(true, address: "change-1", profile: profile, label: "Change 1")
        precondition(settings.configuration.addresses.count == 2)
        settings.setAllTracking(false)
        precondition(settings.configuration.addresses.allSatisfy { !$0.enabled })
        settings.setAllTracking(true)
        precondition(settings.configuration.addresses.count == 2)
        precondition(settings.configuration.addresses.allSatisfy { $0.enabled })
        precondition(!settings.isTracking(address: "receive-2", network: "testnet-10"))
        let restored = NotificationSettings(storage: storage)
        precondition(restored.configuration == settings.configuration)
        restored.setTracking(true, address: "receive-1", profile: profile, label: "Receive 1")
        precondition(restored.configuration.addresses.first { $0.id == id }?.enabled == true)
        restored.removeAddress(id: id)
        precondition(!restored.isTracking(address: "receive-1", network: "testnet-10"))
        precondition(restored.configuration.addresses.count == 1)
        precondition(restored.isTracking(address: "change-1", network: "testnet-10"))
        // Derivation does not enroll anything: the model no longer observes address pools.
        var expanded = profile
        expanded.receiveAddresses.append("receive-3")
        precondition(!restored.isTracking(address: expanded.receiveAddresses.last!, network: expanded.network))
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(restored.configuration)) as! [String: Any]
        old.removeValue(forKey: "individualAddressTracking")
        old["backendURL"] = "https://backend.example"
        old["topic"] = "test-topic"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: old).write(to: directory.appending(path: "notification-settings.json"))
        let migrated = NotificationSettings(storage: storage)
        precondition(migrated.storageError == nil)
        precondition(migrated.configuration.addresses.isEmpty && migrated.configuration.accounts.isEmpty)
        precondition(migrated.configuration.backendURL == "https://backend.example")
        precondition(migrated.configuration.topic == "test-topic")
        precondition(NotificationSettings(storage: storage).configuration == migrated.configuration)
        let namesDirectory = FileManager.default.temporaryDirectory.appending(path: "notification-names-\(UUID())")
        let namesStorage = ProtectedWalletStorage(directoryURL: namesDirectory)
        let named = NotificationSettings(storage: namesStorage)
        let account = NotificationAccount(id: profile.stableIdentity,name: profile.name,network: profile.network)
        named.setWalletNotificationName("My Wallet",account: account)
        precondition(named.configuration.addresses.isEmpty) // Naming is not account enrollment.
        named.setTracking(true,address:"receive-1",profile:profile,label:"Receive 1")
        named.setTracking(true,address:"change-1",profile:profile,label:"Change 1")
        precondition(named.configuration.addresses.allSatisfy { named.configuration.notificationName(for:$0) == "My Wallet" })
        named.update { $0.addresses[0].notificationName = "Individual" }
        precondition(named.configuration.notificationName(for:named.configuration.addresses[0]) == "Individual")
        precondition(named.configuration.notificationName(for:named.configuration.addresses[1]) == "My Wallet")
        precondition(named.addExternalAddress(address:"external-fixture",network:"testnet-10",name:"Entity X"))
        precondition(!named.addExternalAddress(address:"external-fixture",network:"testnet-10",name:"Duplicate"))
        precondition(!named.addExternalAddress(address:"receive-1",network:"testnet-10",name:"Duplicate wallet address"))
        let external = named.configuration.addresses.last!
        precondition(external.accountID == nil && named.configuration.notificationName(for:external) == "Entity X")
        for entry in named.configuration.addresses where entry.accountID == account.id {
            named.removeAddress(id:entry.id)
        }
        precondition(named.configuration.accounts.first?.notificationName == "My Wallet")
        named.setTracking(true,address:"receive-3",profile:profile,label:"Receive 3")
        precondition(named.configuration.notificationName(for:named.configuration.addresses.last!) == "My Wallet")
        let reopened = NotificationSettings(storage:namesStorage)
        precondition(reopened.configuration == named.configuration)
        let legacy = try JSONDecoder().decode(NotificationAccount.self,from:Data("{\"id\":\"fixture\",\"name\":\"Wallet\",\"network\":\"mainnet\"}".utf8))
        precondition(legacy.notificationName == nil)
        print("Passed per-address selection, pause/resume, deduplication, network separation, removal, persistence, and legacy reset checks")
    }
}
