"""Host-only production history-reader checks; no simulator or live network calls."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
artifacts = Path(tempfile.mkdtemp(prefix="KasSigner-Incremental-History-"))

def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]

wallet = (root / "KasSigner/Models/WalletStore.swift").read_text()
network = (root / "KasSigner/Models/AppPreferences.swift").read_text()
history = (root / "KasSigner/Services/WalletSyncService.swift").read_text()
parts = {
    "Storage.swift": section(wallet, "import Foundation", "private struct WalletPersistentState"),
    "Transactions.swift": "import Foundation\n" + section(wallet, "enum WalletTransactionDirection:", "enum SendSessionStage:"),
    "Network.swift": "import Foundation\n" + section(network, "enum KaspaNetwork:", "enum AppearanceTheme:"),
    "History.swift": history[:history.index("@MainActor\nfinal class WalletSnapshotCache")].replace("import Network\n", ""),
}
parts["GraphCache.swift"] = "import Foundation\n" + section(history,
    "@MainActor\nfinal class TransactionGraphCache", "/// Live node reads never wait")
for name, content in parts.items():
    (artifacts / name).write_text(content)
for name in ["IncrementalHistoryChecks", "CoinbaseDecodingChecks", "ConfirmationMetadataChecks"]:
    executable = artifacts / name
    subprocess.run(["swiftc", *[str(artifacts / part) for part in parts],
                    str(root / "KasSigner/Models/WalletProfile.swift"),
                    str(root / "Tests" / (name + ".swift")), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
print("Artifacts:", artifacts)
