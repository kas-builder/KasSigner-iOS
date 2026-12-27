"""Run the actual import UTXO-sync method with saved and pending account stores."""
from pathlib import Path
import subprocess, tempfile
root = Path(__file__).resolve().parents[1]
work = Path(tempfile.mkdtemp(prefix="KasSigner-Import-UTXOs-"))
s = (root / 'KasSigner/Services/WalletSyncService.swift').read_text()
w = (root / 'KasSigner/Models/WalletStore.swift').read_text()
def section(source, start, end):
    a = source.index(start)
    return source[a:source.index(end, a)]
models = section((root/'KasSigner/Models/WalletSyncModels.swift').read_text(), 'struct WalletBalanceInfo:', 'enum UTXOKYCStatus:')
selected = section(w, '    var selectedProfile: WalletProfile?', '    /// Earlier releases did not rebuild Testnet history.')
lane = section(s, '// Shares current-address node reads', '@MainActor\nfinal class WalletSyncService:')
context = section(s, '    func refreshContext(', '    @Published private(set) var state:')
key = section(s, '    private struct SnapshotQueryKey:', '    private let pathMonitor')
query = section(s, '    private func querySnapshot(', '    /// Wallet pull-to-refresh:')
discover = section(s, '    private func syncWithAddressDiscovery(', '    private func cancelRefreshRequests(').replace('private func syncWithAddressDiscovery(', 'func syncWithAddressDiscovery(')
source = '''import Foundation
 enum KaspaNetwork: String, CaseIterable { case mainnet; case testnet10 = "testnet-10" }
 @MainActor final class AppPreferences { var network = KaspaNetwork.mainnet; var nodeConfiguration: [String: Any] { ["network": network.rawValue] } }
 @MainActor final class WalletStore {
  var profiles: [WalletProfile] = []; var pendingImportedProfile: WalletProfile?
  var selectedProfileID: UUID?; var activeNetwork = KaspaNetwork.mainnet
  var pendingAccountDeletionIDs = Set<UUID>(); var updates = 0
  func update(_ profile: WalletProfile) { updates += 1 }
  func setLastViewedReceiveIndex(_ index: Int, for id: UUID, addressCount: Int) {}
 ''' + selected + '''
 }
 struct WalletImportResult { let receiveAddresses: [String]; let changeAddresses: [String] }
 @MainActor final class KasSignerEngine {
  enum EngineError: Error { case javascript(String) }
  func syncWallet(_ p: WalletProfile, nodeConfiguration: [String: Any]) async throws -> WalletSyncPayload { throw URLError(.badServerResponse) }
  func extendAddresses(for p: WalletProfile, receiveCount: Int, changeCount: Int) async throws -> WalletImportResult { throw URLError(.badServerResponse) }
 }
 ''' + models + lane + '''
 @MainActor final class Service {
  struct NodeContext: Equatable { let network: KaspaNetwork; @MainActor init(_ p: AppPreferences) { network = p.network } }
  struct RefreshContext: Equatable { let profileID: UUID; let generation: UInt64; let node: NodeContext }
  var activeProfileID: UUID?; var activeProfileGeneration: UInt64 = 1; var activeNetwork = KaspaNetwork.mainnet
  var snapshot: WalletSyncPayload?
  var walletSyncOverride: ((WalletProfile, [String: Any]) async throws -> WalletSyncPayload)?
 ''' + key + context + query + discover + '}\n'
(work/'Production.swift').write_text(source)
exe = work/'checks'
subprocess.run(['swiftc',str(root/'KasSigner/Models/WalletProfile.swift'),str(work/'Production.swift'),
    str(root/'Tests/PendingImportUTXOChecks.swift'),'-o',str(exe)],check=True)
subprocess.run([str(exe)],check=True)
print('Artifacts:',work)
