"""Exercise the actual Transactions refresh entry point with cancellation and hint failure."""
from pathlib import Path
import subprocess, tempfile
root=Path(__file__).resolve().parents[1]
work=Path(tempfile.mkdtemp(prefix="KasSigner-Transactions-Refresh-"))
view=(root/"KasSigner/Views/ActivityView.swift").read_text()
a=view.index("    private func refreshHistory(");b=view.index("    private func beginCSVExport",a)
member=view[a:b].replace("private func", "func")
fixture=r'''
import Foundation
struct WalletUTXO {let id:String;let txID:String}
struct Snapshot {let utxos:[WalletUTXO]}
struct Profile {let id:UUID;var requiresInitialHistorySync=false; var network="mainnet"}
@MainActor final class Store {
 let profiles:[Profile];var selectedProfileID:UUID?
 init(_ profile:Profile){profiles=[profile];selectedProfileID=profile.id}
 var selectedProfile:Profile?{profiles.first{$0.id==selectedProfileID}}
 func reloadCachedTransactions(profileID:UUID){}
 func recordObservedUTXOTransactions(profileID:UUID,addedUTXOs:[WalletUTXO]){}
}
@MainActor final class Engine {
 var failHints = false
 func addressesOwningUTXOs(_ outputs:[WalletUTXO],profile:Profile)async throws->[String]{ if failHints { throw URLError(.badServerResponse) }; return ["owner"] }
}
@MainActor final class Sync {
 enum Reason {case manual,historyScreen};enum Work:Hashable{case wallet,transactionHistory,confirmationScore}
 enum History {case full,incremental}
 struct Request {let reason:Reason;let work:Set<Work>;var force=false;var forceTransactionHistory=false;var historyMode=History.incremental}
 var snapshot:Snapshot?=Snapshot(utxos:[WalletUTXO(id:"removed:0",txID:"removed")])
 var pending:CheckedContinuation<Void,Never>?;var queued=Set<String>();var incoming=Set<String>()
 var holdPending=true;var forced=false;var outgoingFallback=false
 struct Context {let id:UUID}
 func refreshContext(profile:Profile,preferences:Int)->Context?{Context(id:profile.id)}
 func isCurrent(_ context:Context,walletStore:Store,preferences:Int)->Bool{!Task.isCancelled && walletStore.selectedProfileID == context.id}
 func saveTargetedReconciliation(ids:[String],outpoints:Set<String>,profile:Profile,walletStore:Store){incoming.formUnion(ids);queued.formUnion(outpoints)}
 @discardableResult
 func refresh(_ request:Request,profile:Profile,walletStore:Store,engine:Engine,preferences:Int)async->Snapshot {
  if request.work.contains(.wallet){snapshot=Snapshot(utxos:[WalletUTXO(id:"new:0",txID:"new")])};return snapshot!
 }
 func completedWalletSnapshot(from result:Snapshot,walletStore:Store,preferences:Int)->Snapshot?{result}
 func reconcilePendingTransactions(profile:Profile,walletStore:Store,force:Bool=false)async {forced=force;if holdPending {await withCheckedContinuation{pending=$0}}}
 func reconcileTransactionIDs(_ ids:[String],profile:Profile,walletStore:Store)async{}
 func reconcileRecentOutgoingTransactions(removedOutpointIDs:Set<String>=[],addresses:[String],profile:Profile,walletStore:Store)async {
  // The real method guards Task cancellation before it can enqueue.
  guard !Task.isCancelled else{return};queued.formUnion(removedOutpointIDs);if !removedOutpointIDs.isEmpty && addresses.isEmpty {outgoingFallback=true}
 }
 func reconcileTransactionsObservedByOtherWallets(profile:Profile,walletStore:Store)async{}
 func completeTransactionHistoryReconciliation(profileID:UUID,walletStore:Store){}
}
@MainActor final class Harness {
 let walletStore:Store;let syncService=Sync();let engine=Engine();let preferences=0
 init(_ network:String){walletStore=Store(Profile(id:UUID(),network:network))}
 func onRetryInitialHistory()async{}
'''

checks=r'''

}
@main struct Checks {
 @MainActor static func main() async throws {
  for network in ["mainnet", "testnet-10"] {
   let h=Harness(network);let task=Task{await h.refreshHistory(force:true)}
   for _ in 0..<500 {if h.syncService.pending != nil {break};try await Task.sleep(for:.milliseconds(10))}
   precondition(h.syncService.pending != nil, "Pending fixture was never reached")
   precondition(h.syncService.queued == ["removed:0"] && h.syncService.incoming == ["new"], "Repair IDs must be saved before indexer awaits")
   precondition(h.syncService.forced)
   task.cancel();h.syncService.pending?.resume();await task.value
   precondition(h.syncService.queued == ["removed:0"])
   let fallback=Harness(network);fallback.syncService.holdPending=false;fallback.engine.failHints=true
   await fallback.refreshHistory(force:true)
   precondition(fallback.syncService.outgoingFallback, "Hint failure must still schedule outgoing repair")
   print("PASS \(network): Transactions persists incoming/outgoing repair before cancellation, forces explicit retry, and repairs outgoing with failed address hints")
  }
 }
}
'''

source=work/"Checks.swift"
source.write_text(fixture+member+checks)
subprocess.run(["swiftc","-parse-as-library",str(source),"-o",str(work/"checks")],check=True,timeout=120)
subprocess.run([str(work/"checks")],check=True,timeout=30)
print("Artifacts:",work)
