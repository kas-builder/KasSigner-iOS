"""Host checks of production discovery and activity requests; no simulator."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
artifacts = Path(tempfile.mkdtemp(prefix="KasSigner-Address-Discovery-"))

def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]

wallet = (root / "KasSigner/Models/WalletStore.swift").read_text()
network = (root / "KasSigner/Models/AppPreferences.swift").read_text()
history = (root / "KasSigner/Services/WalletSyncService.swift").read_text()
import_model = (root / "KasSigner/Models/WalletImportResult.swift").read_text()
parts = {
    "Storage.swift": section(wallet, "import Foundation", "private struct WalletPersistentState"),
    "Transactions.swift": "import Foundation\n" + section(wallet, "enum WalletTransactionDirection:", "enum SendSessionStage:"),
    "Network.swift": "import Foundation\n" + section(network, "enum KaspaNetwork:", "enum AppearanceTheme:"),
    "History.swift": history[:history.index("@MainActor\nfinal class WalletSnapshotCache")].replace("import Network\n", ""),
    "Discovery.swift": "import Foundation\n" + section(import_model, "struct WalletImportResult:", "    func validateAddressPools(") + "}\n"
        + "enum WalletSyncService {\n" + section(history, "    struct DiscoveryPlan:", "    struct TransactionHistoryProgress:")
        + section(history, "    static func discoverHistoricalAddresses(", "    private func syncWithAddressDiscovery(") + "}\n",
}
parts["History.swift"] += parts.pop("Discovery.swift")
for name, content in parts.items():
    (artifacts / name).write_text(content)
executable = artifacts / "AddressDiscoveryChecks"
subprocess.run(["swiftc", *[str(artifacts / name) for name in parts],
    str(root / "KasSigner/Models/WalletProfile.swift"),
    str(root / "Tests/AddressDiscoveryChecks.swift"), "-o", str(executable)], check=True)
subprocess.run([str(executable)], check=True)
print("Artifacts:", artifacts)
