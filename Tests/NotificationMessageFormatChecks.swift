// Host-only checks of preview formatting and protected configuration compatibility.
import Foundation

enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }

@main struct NotificationMessageFormatChecks {
    struct Example: Decodable {
        let name: String
        let changeSompi: Int64
        let balanceSompi: Int64
        let network: String
        let format: NotificationMessageFormat
        let expected: String
    }
    @MainActor static func main() throws {
        let examples = try JSONDecoder().decode([Example].self,from: Data(contentsOf:
            URL(fileURLWithPath: CommandLine.arguments[1])))
        for example in examples {
            let actual = example.format.body(name: "Entity X",changeSompi: example.changeSompi,
                balanceSompi: example.balanceSompi,symbol: example.network == "testnet-10" ? "TKAS" : "KAS")
            precondition(actual == example.expected,"\(example.name): \(actual)")
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "message-format-\(UUID())")
        let storage = ProtectedWalletStorage(directoryURL: directory)
        let settings = NotificationSettings(storage: storage)
        settings.update {
            $0.addresses = [NotificationAddress(address: "fixture",label: "Receive 16",network: "mainnet")]
            $0.messageFormat = NotificationMessageFormat(title:"Entity Alerts",decimalPlaces:1,showTotalBalance:true)
            $0.addresses[0].notificationName = "Entity X"
        }
        precondition(settings.storageError == nil)
        let restored = NotificationSettings(storage: storage)
        precondition(restored.configuration == settings.configuration)
        precondition(restored.configuration.addresses[0].displayNotificationName == "Entity X")
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings.configuration)) as! [String:Any]
        old.removeValue(forKey:"messageFormat")
        var addresses = old["addresses"] as! [[String:Any]]
        addresses[0].removeValue(forKey:"notificationName"); old["addresses"]=addresses
        let decoded = try JSONDecoder().decode(NotificationConfiguration.self,from: JSONSerialization.data(withJSONObject:old))
        precondition(decoded.effectiveMessageFormat == NotificationMessageFormat())
        precondition(decoded.addresses[0].displayNotificationName == "Receive 16")
        precondition(decoded.addresses.count == 1 && decoded.individualAddressTracking == true)
        print("Passed \(examples.count) shared preview/backend formatting examples and persistence/legacy compatibility checks")
    }
}
