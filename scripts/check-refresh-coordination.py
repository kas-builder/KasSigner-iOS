"""Exercise production lifecycle, snapshot, and vault coordination without a simulator."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
work = Path(tempfile.mkdtemp(prefix="KasSigner-Refresh-Coordination-"))
sync = (root / "KasSigner/Services/WalletSyncService.swift").read_text()
vault = (root / "KasSigner/Models/ProtectedVaultStore.swift").read_text()
def section(source, start, end):
    first = source.index(start)
    return source[first:source.index(end, first)]
coordinators = "import Foundation\nimport Combine\n" + section(sync,
    "/// Live node reads never wait", "@MainActor\nfinal class WalletSyncService")
coordinators += "\nstruct WalletUTXO: Equatable { let value: Int }\n" + section(vault,
    "@MainActor\nfinal class VaultRefreshCoordinator", "@MainActor\nfinal class ProtectedVaultStore")
source = work / "Coordinators.swift"
source.write_text(coordinators)
for name in ["WalletLifecycleRefreshChecks", "WalletSnapshotQueryChecks", "VaultRefreshCoordinationChecks", "WalletFollowUpCoordinationChecks"]:
    executable = work / name
    subprocess.run(["swiftc", str(source), str(root / "Tests" / (name + ".swift")), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
print("Artifacts:", work)
