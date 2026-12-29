"""Run the production Add Account scan handler with public fixtures on macOS."""
from pathlib import Path
import json
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
view = (root / "KasSigner/Views/AddWalletView.swift").read_text()
preferences = (root / "KasSigner/Models/AppPreferences.swift").read_text()
parser = view[view.index("enum KpubQRPayloadError:"):view.index("struct AddWalletView:")]
scanner = view[view.index("    @MainActor\n    private func processKpubScan"):
               view.index("    private func resetKpubScanner()")]
network = preferences[preferences.index("enum KaspaNetwork:"):preferences.index("enum AppearanceTheme:")]
harness = '''
@MainActor
private final class ScanHarness {
    enum Feedback { case accepted, rejected }
    let usesPublicImport = true
    struct Preferences { let network: KaspaNetwork }
    let preferences: Preferences
    let addressFormat: WalletAddressFormat
    let engine: Engine
    var lastScannedFrame = ""
    var isProcessingScan = false
    var scannerFeedback: Feedback?
    var scannerProgressText = ""
    var kpub = ""
    var errorMessage: String?
    var isShowingScanner = true

    final class Engine {
        var decodeCalls = 0
        let completedHex: String

        init(completedHex: String) { self.completedHex = completedHex }
        func decodeQRFrame(_ frame: String) async throws -> String? {
            decodeCalls += 1
            return completedHex
        }
        func decoderProgress() async throws -> (count: Int, total: Int) { (1, 1) }
        func resetQRDecoder() async throws {}
        func importM5Account(_ value: String, format: WalletAddressFormat, network: KaspaNetwork) async throws -> String {
            try KpubQRPayload.importKey(value, format: format, network: network)
        }
    }

    init(network: KaspaNetwork, format: WalletAddressFormat, completedHex: String) {
        preferences = Preferences(network: network)
        addressFormat = format
        engine = Engine(completedHex: completedHex)
    }

    func scan(_ payload: String) async { await processKpubScan(payload) }
''' + scanner + '''
}

@main
struct QRChecks {
    @MainActor static func main() async throws {
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf:
            URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: Any]
        let key = fixture["kpub"] as! String
        let payload = CommandLine.arguments[2]

        for network in KaspaNetwork.allCases {
            let tagged = (network == .mainnet ? "kip22m:" : "kip22:") + key
            let wrongNetwork = (network == .mainnet ? "kip22:" : "kip22m:") + key
            let kip22 = ScanHarness(network: network, format: .kip22, completedHex: payload)
            await kip22.scan(tagged)
            precondition(kip22.scannerFeedback == .accepted && kip22.kpub == tagged)

            let standard = ScanHarness(network: network, format: .standard, completedHex: payload)
            await standard.scan("KSBIN:01")
            precondition(standard.scannerFeedback == .accepted && standard.engine.decodeCalls == 1)
            precondition(standard.kpub == key && !standard.isShowingScanner)

            for (format, qr, error) in [
                (WalletAddressFormat.standard, tagged, "Choose KIP-22 to import this account."),
                (.kip22, "KSBIN:01", "Choose P2PK to import this account."),
                (.kip22, wrongNetwork, "This KIP-22 export is for a different network.")
            ] {
                let rejected = ScanHarness(network: network, format: format, completedHex: payload)
                await rejected.scan(qr)
                precondition(rejected.scannerFeedback == .rejected && rejected.scannerProgressText == error)
                precondition(rejected.kpub.isEmpty && rejected.isShowingScanner && rejected.engine.decodeCalls == 0)
            }
            print("PASS \\(network.rawValue): matching QR scans, both format mismatches and wrong network")
        }
    }
}
'''

# The decoded legacy frame is a V1 header plus a raw public account key.
# Reuse a fixed public fixture; the scanner test does not derive or sign with it.
fixture_path = root / "Tests/Fixtures/Kip22Account.json"
key = json.loads(fixture_path.read_text())["kpub"]
alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
number = 0
for letter in key:
    number = number * 58 + alphabet.index(letter)
payload = "01" + number.to_bytes(82, "big")[:78].hex()

with tempfile.TemporaryDirectory(prefix="KasSigner-M5-QR-") as directory:
    source = Path(directory) / "QRChecks.swift"
    executable = source.with_suffix("")
    source.write_text("import Foundation\nimport CryptoKit\n" + network + parser + harness)
    subprocess.run(["swiftc", str(source), str(root / "KasSigner/Models/WalletProfile.swift"),
                    "-o", str(executable)], check=True)
    subprocess.run([str(executable), str(fixture_path), payload], check=True)
