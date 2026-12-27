"""Run the production RootView live-event methods against stalled history/vault fixtures."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
work = Path(tempfile.mkdtemp(prefix="KasSigner-Live-Refresh-Isolation-"))
view = (root / "KasSigner/Views/RootView.swift").read_text()
sync = (root / "KasSigner/Services/WalletSyncService.swift").read_text()
def member(source, marker):
    start = source.index(marker)
    position = source.index("{", start) + 1
    depth = 1
    while depth:
        if source[position] == "{": depth += 1
        if source[position] == "}": depth -= 1
        position += 1
    # RootView is a value type; the reference-type fixture needs explicit captures.
    return (source[start:position].replace("private func", "func")
            .replace("Task {\n", "Task { [self] in\n")
            .replace("isCurrent: { isRefreshCurrent", "isCurrent: { [self] in isRefreshCurrent")
            .replace("}) { spent in", "}) { [self] spent in")) + "\n"
coordinator_start = sync.index("/// Live node reads never wait")
coordinator_end = sync.index("// Shares the complete lifecycle pass", coordinator_start)
source = "import Foundation\nimport Combine\n" + sync[coordinator_start:coordinator_end]
source += '''
enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }
struct WalletUTXO { let txID: String; var id: String { txID + ":0" } }
struct Snapshot { let utxos: [WalletUTXO]; var nodeURL: String { "wss://fixture.invalid" } }
@MainActor final class AppPreferences { var network: String; init(_ network: String) { self.network = network } }
@MainActor final class Stall {
 var calls = 0; var blocked = true
 var pending: [CheckedContinuation<Void, Never>] = []
 func run() async { calls += 1; if blocked { await withCheckedContinuation { pending.append($0) } } }
 func release() { blocked = false; let saved = pending; pending = []; saved.forEach { $0.resume() } }
}
@MainActor final class WalletStore {
 var profiles: [WalletProfile]; var selectedProfileID: UUID?
 var reloads = 0; var observed = Set<String>()
 init(_ profile: WalletProfile) { profiles = [profile]; selectedProfileID = profile.id }
 var selectedProfile: WalletProfile? { profiles.first { $0.id == selectedProfileID } }
 func recordObservedUTXOTransactions(profileID: UUID, addedUTXOs: [WalletUTXO]) { observed.formUnion(addedUTXOs.map(\\.txID)) }
 func reloadCachedTransactions(profileID: UUID) { reloads += 1 }
}
@MainActor final class KasSignerEngine {
 var resolved = Set<String>()
 func addressesOwningUTXOs(_ utxos: [WalletUTXO], profile: WalletProfile) async throws -> [String] {
  resolved.formUnion(utxos.map(\\.id)); return ["fixture-owner"]
 }
}
@MainActor final class ProtectedVaultStore {
 let stall = Stall()
 func watchedAddresses(for id: UUID) -> [String] { [] }
 func refreshProgrammableUTXOs(profile: WalletProfile, engine: KasSignerEngine,
  preferences: AppPreferences, isCurrent: @escaping () -> Bool) async {
  guard isCurrent() else { return }; await stall.run()
 }
}
@MainActor final class WalletSyncService {
 enum RefreshReason: Hashable { case liveNotification, scheduled; var needsFreshPass: Bool { self == .liveNotification } }
 struct RefreshRequest { let reason: RefreshReason; let work: Set<Work> }
 enum Work { case wallet }
 struct RefreshContext: Equatable { let profileID: UUID; let network: String }
 struct RefreshResult {}
 var snapshot: Snapshot?; var next: Snapshot; var reads = 0
 var incoming = Set<String>(); var removed = Set<String>(); var historyNudges = 0
 let pendingStall = Stall()
 init(_ initial: Snapshot) { snapshot = initial; next = initial }
 func refreshContext(profile: WalletProfile, preferences: AppPreferences) -> RefreshContext? {
  guard profile.network == preferences.network else { return nil }
  return RefreshContext(profileID: profile.id, network: profile.network)
 }
 func isCurrent(_ context: RefreshContext, walletStore: WalletStore, preferences: AppPreferences) -> Bool {
  !Task.isCancelled && walletStore.selectedProfileID == context.profileID && preferences.network == context.network
 }
 func refresh(_ request: RefreshRequest, profile: WalletProfile, walletStore: WalletStore,
  engine: KasSignerEngine, preferences: AppPreferences) async -> RefreshResult {
  reads += 1; snapshot = next; return RefreshResult()
 }
 func completedWalletSnapshot(from: RefreshResult, walletStore: WalletStore, preferences: AppPreferences) -> Snapshot? { snapshot }
 func saveTargetedReconciliation(ids: [String], outpoints: Set<String>, profile: WalletProfile, walletStore: WalletStore) {
  incoming.formUnion(ids); removed.formUnion(outpoints)
 }
 func requestIncrementalHistoryRefresh(profile: WalletProfile, walletStore: WalletStore) { historyNudges += 1 }
 func resumeTargetedReconciliation(profile: WalletProfile, walletStore: WalletStore) {}
 func reconcilePendingTransactions(profile: WalletProfile, walletStore: WalletStore) async { await pendingStall.run() }
 func reconcileRecentOutgoingTransactions(removedOutpointIDs: Set<String> = [], addresses: [String],
  profile: WalletProfile, walletStore: WalletStore) async {}
 func reconcileTransactionsObservedByOtherWallets(profile: WalletProfile, walletStore: WalletStore) async {}
}
@MainActor final class LiveRPCFixture {
 var pools: [[String]] = []
 func configure(profile: WalletProfile, nodeURL: String, engine: KasSignerEngine,
  additionalAddresses: [String]) async { pools.append(profile.receiveAddresses + profile.changeAddresses) }
}
@MainActor final class LiveRefreshHarness {
 enum Phase { case active, inactive }
 var scenePhase = Phase.active
 let preferences: AppPreferences; let walletStore: WalletStore; let engine = KasSignerEngine()
 let liveRPCService = LiveRPCFixture()
 let protectedVaultStore = ProtectedVaultStore(); let syncService: WalletSyncService
 var notificationRefreshTask: Task<Void, Never>?
 var notificationRefreshReasons = Set<WalletSyncService.RefreshReason>()
 var notificationRefreshID: UUID?; var notificationRefreshContext: WalletSyncService.RefreshContext?
 let notificationFollowUp = WalletFollowUpCoordinator<WalletSyncService.RefreshContext, [String: WalletUTXO]>()
 init(_ profile: WalletProfile, initial: Snapshot) {
  preferences = AppPreferences(profile.network); walletStore = WalletStore(profile); syncService = WalletSyncService(initial)
 }
 func refreshConfirmationScoreIfNeeded() async {}
'''
for marker in ["    private func refreshKnownAddressPools(", "    private func isRefreshCurrent(", "    private func cancelNotificationRefresh(",
               "    private func scheduleNotificationRefresh(", "    private func performNotificationRefresh(",
               "    private func refreshVaults(", "    private func scheduleNotificationFollowUp("]:
    source += member(view, marker)
source += "}\n"
checks = root / "Tests/LiveRefreshIsolationChecks.swift"
source_file = work / "Harness.swift"
source_file.write_text(source)
executable = work / "Checks"
subprocess.run(["swiftc", str(source_file), str(root / "KasSigner/Models/WalletProfile.swift"), str(checks),
                "-o", str(executable)], check=True)
subprocess.run([str(executable)], check=True)
print("Artifacts:", work)
