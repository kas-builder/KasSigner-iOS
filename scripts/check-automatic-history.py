"""Run production history worker/coordinator on the Mac with mocked HTTP/stores."""
from pathlib import Path
import subprocess
import tempfile
import sys

root = Path(__file__).resolve().parents[1]
work = Path(tempfile.mkdtemp(prefix="KasSigner-Automatic-History-"))
s = (root / "KasSigner/Services/WalletSyncService.swift").read_text()
wallet = (root / "KasSigner/Models/WalletStore.swift").read_text()
def section(text, start, end):
    a = text.index(start)
    return text[a:text.index(end, a)]
def member(marker):
    a = s.index(marker); b = s.index("{", a); depth = 1; end = b + 1
    while depth:
        if s[end] == "{": depth += 1
        if s[end] == "}": depth -= 1
        end += 1
    return s[a:end] + "\n"
parts = {
    "Storage.swift": section(wallet, "import Foundation", "private struct WalletPersistentState"),
    "Transactions.swift": "import Foundation\n" + section(wallet, "enum WalletTransactionDirection:", "enum SendSessionStage:"),
    "Network.swift": "import Foundation\n" + section((root / "KasSigner/Models/AppPreferences.swift").read_text(), "enum KaspaNetwork:", "enum AppearanceTheme:"),
    "History.swift": s[:s.index("@MainActor\nfinal class WalletSnapshotCache")].replace("import Network\n", ""),
}
helpers = section(s, "    @MainActor\n    private final class RefreshWaiter", "    private struct QueuedRefreshRequest")
queue = section(s, "    private struct HistoryRefreshRequest", "    enum State:")
methods = section(s, "    func runOrJoinInitialHistory(", "    func retryInitialHistoryPersistenceIfNeeded(")
# A standalone attribute precedes the end marker; it belongs to that next method.
methods = methods.removesuffix("    ")
if methods.rstrip().endswith("@discardableResult"):
    methods = methods[:methods.rfind("    @discardableResult")]
reconciliation = member("    func completeTransactionHistoryReconciliation(")
worker = '''import Foundation
import Combine
@MainActor final class WalletStore {
 var profiles: [WalletProfile]; var selectedProfileID: UUID?
 var transactions: [WalletTransaction] = []
 var pendingTransactions: [WalletTransaction] = []
 var transactionRevision = 0
 var historyWrites = 0
 let storage: ProtectedWalletStorage
 init(_ profile: WalletProfile, storage: ProtectedWalletStorage) { profiles=[profile];selectedProfileID=profile.id;self.storage=storage }
 func mergeSyncedTransactions(_ rows: [WalletTransaction], profileID: UUID) -> Bool {
  var existing=Dictionary(transactions.map { ($0.transactionID,$0) },uniquingKeysWith: {a,_ in a})
  for row in rows { existing[row.transactionID]=row }
  do { try storage.saveVerified(Array(existing.values),fileName:"worker-history.json");transactions=Array(existing.values);pendingTransactions=transactions.filter { $0.requiresAcceptanceResolution };return true }
  catch { return false }
 }
 func persistTransactionHistory(profileID: UUID) -> Bool {
  historyWrites += 1
  do { try storage.saveVerified(transactions,fileName:"worker-history.json");return true } catch { return false }
 }
 func completeInitialHistorySync(profileID: UUID) -> Bool {
  guard let index=profiles.firstIndex(where:{$0.id==profileID}) else{return false}
  profiles[index].requiresInitialHistorySync=false;return true
 }
}
@MainActor final class TransactionGraphCache {
 static let shared=TransactionGraphCache()
 func save(_ graphs:[TransactionGraphDetails], profileID:UUID) async {}
}
@MainActor final class WalletSyncService {
'''
store_merge = section(wallet, "    @discardableResult\n    func identifyCoinbaseTransactions(", "    func reloadCachedTransactions(")
worker = worker.replace(" func completeInitialHistorySync(", store_merge + " func completeInitialHistorySync(", 1)
worker += member("    enum RefreshReason:") + member("    enum RefreshWork:") + member("    enum HistoryRefreshMode")
worker += "    enum AddressDiscoveryPolicy { case lightweight, comprehensive }\n"
worker += member("    struct RefreshRequest {") + member("    enum RefreshOutcome:") + member("    struct TransactionHistoryProgress:")
worker += helpers + queue + '''
 var activeProfileID: UUID?; var activeProfileGeneration: UInt64=0
 var targetedReconciliationRun: (id:UUID,task:Task<Void,Never>)?
 let targetedReconciliation: TargetedReconciliationStore
 var targetedReconciliationError: String?
 var coinbaseClassificationRun: (id: UUID, task: Task<Void, Never>)?
 var coinbaseClassificationChecked: [UUID: Set<String>] = [:]
 var coinbaseClassificationRetryAfter: [UUID: Date] = [:]
 var transactionReconciliationInFlight: [TransactionReconciliationLookup: UUID] = [:]
 var confirmationSchedule = ConfirmationReconciliationSchedule()
 var confirmationNow: () -> Date = { Date() }
 var virtualBlueScore: UInt64?
 var confirmationResolutionInFlight: [UUID: UUID] = [:]
 var networkAvailability: (() -> Bool)? = {true}; var isNetworkAvailable=true
 var transactionHistoryError: String?; var transactionHistoryUpdatedAt: Date?
 var progressSamples: [TransactionHistoryProgress] = []
 var transactionHistoryProgress: TransactionHistoryProgress? {
  didSet { if let value = transactionHistoryProgress { progressSamples.append(value) } }
 }
 var isRefreshingTransactionHistory=false
 var transactionProgressStallTask: Task<Void,Never>?
 struct HistoryAttempt { let id=UUID();let generation:UInt64;let startedAt=Date() }
 var lastTransactionHistoryAttempt:[UUID:HistoryAttempt]=[:]
 var transactionHistoryProfilesInFlight:[UUID:UInt64]=[:]
 var initialHistoryReadyToRevealProfileID:UUID?
 var pendingInitialHistoryPersistence:(profileID:UUID,generation:UInt64,history:TransactionHistorySyncResult)?
 var initialHistoryRun:(id:UUID,profileID:UUID,generation:UInt64,task:Task<Void,Never>)?
 private var historyRefreshRun:RefreshRun<HistoryRefreshRequest>?
 private var queuedHistoryRefresh:HistoryRefreshRequest?
 var pendingHistoryReconciliation:(profileID:UUID,generation:UInt64,allowInitialReveal:Bool)?
 let transactionHistoryClient:TransactionHistoryClient;let historyCheckpoints:TransactionHistoryCheckpointStore
 var hasPendingIncrementalHistory=false;var historyRuntimeActive=true
 var incrementalContinuation:(id:UUID,task:Task<Void,Never>)?
 var initialReconciliationGranted:(profileID:UUID,generation:UInt64)?
 init(profile:WalletProfile,client:TransactionHistoryClient,checkpoints:TransactionHistoryCheckpointStore, targeted:TargetedReconciliationStore?=nil) {
  activeProfileID=profile.id;transactionHistoryClient=client;historyCheckpoints=checkpoints
  targetedReconciliation=targeted ?? TargetedReconciliationStore(storage:ProtectedWalletStorage(directoryURL:FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)))
 }
 func scheduleTransactionProgressStall(profileID:UUID,generation:UInt64) {}
 func isReconciliationCurrent(_ id:UUID,generation:UInt64,walletStore:WalletStore)->Bool {
  !Task.isCancelled && activeProfileID==id && activeProfileGeneration==generation && walletStore.selectedProfileID==id
 }
'''
worker += member("    func saveTargetedReconciliation(") + member("    func reconcileTransactionIDs(") + member("    func reconcileRecentOutgoingTransactions(") + member("    func resumeTargetedReconciliation(") + methods + reconciliation + member("    func scheduleCoinbaseClassification(") + member("    func reconcilePendingTransactions(") + member("    func confirmationMaintenanceDelay(") + "}\n"
parts["Worker.swift"] = worker
for name, content in parts.items(): (work / name).write_text(content)
# Assert the real entry points pass the new mode to the real shared worker.
assert "mode: request.historyMode" in s
assert "mode: historyMode" in s
assert "historyMode: HistoryRefreshMode = .incremental" in s
for check in sys.argv[1:] or ["AutomaticHistoryWorkerChecks", "ConfirmationReconciliationChecks", "MiningHistoryVisibilityChecks", "TargetedReconciliationChecks", "AdaptiveConfirmationChecks"]:
    exe = work / check
    subprocess.run(["swiftc", *[str(work / p) for p in parts], str(root / "KasSigner/Models/WalletProfile.swift"),
                    str(root / "Tests" / (check + ".swift")), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print("Artifacts:", work)
