"""Verify production lightweight balance methods and Wallet/UTXOs pull-to-refresh entry points."""
from pathlib import Path
import subprocess,tempfile
root=Path(__file__).resolve().parents[1];work=Path(tempfile.mkdtemp(prefix='Wallet-Balance-Service-',dir='/private/tmp'))
s=(root/'KasSigner/Services/WalletSyncService.swift').read_text()
def extract(source,start,end):
 a=source.index(start);return source[a:source.index(end,a)]
lane=extract(s,'// Shares current-address node reads','@MainActor\nfinal class WalletSyncService:')
methods=extract(s,'    private func querySnapshot(','    private func scheduleBalanceReconciliation(')
context=extract(s,'    func refreshContext(','    private func isReconciliationCurrent(')
key=extract(s,'    private struct SnapshotQueryKey:','    private let pathMonitor')
models=(root/'KasSigner/Models/WalletSyncModels.swift').read_text()
models=extract(models,'struct WalletBalanceInfo:','enum UTXOKYCStatus:')
def member(source,marker):
 a=source.index(marker);b=source.index('{',a);depth=1;end=b+1
 while depth:
  if source[end]=='{':depth+=1
  if source[end]=='}':depth-=1
  end+=1
 return source[a:end].replace('private func','func')+'\n'
wallet_entry=member((root/'KasSigner/Views/WalletHomeView.swift').read_text(),'    private func refreshSelectedWallet(force:')
utxo_entry=member((root/'KasSigner/Views/RootView.swift').read_text(),'    private func refreshUTXOs()')
source='import Foundation\n'+models+lane+r'''
enum KaspaNetwork:String,CaseIterable { case mainnet; case testnet10="testnet-10" }
@MainActor final class AppPreferences { var network=KaspaNetwork.mainnet;var nodeConfiguration:[String:Any]=["network":"mainnet"] }
@MainActor final class WalletStore {
 var profiles:[WalletProfile]=[];var selectedProfileID:UUID?
 var selectedProfile:WalletProfile?{profiles.first{$0.id==selectedProfileID}}
}
@MainActor final class WalletSnapshotCache {
 static let shared=WalletSnapshotCache();var writes=0
 func save(_ value:WalletSyncPayload,profileID:UUID){writes += 1}
}
@MainActor final class KasSignerEngine {
 var calls=0
 func syncWallet(_ profile:WalletProfile,nodeConfiguration:[String:Any])async throws->WalletSyncPayload {
  calls += 1;throw URLError(.badServerResponse)
 }
}
@MainActor final class Service {
 enum RefreshReason {case activation}
 enum RefreshWork {case wallet,transactionHistory}
 struct RefreshRequest {let reason:RefreshReason;let work:Set<RefreshWork>}
 var regularRefreshes=0
 func refresh(_ request:RefreshRequest,profile:WalletProfile,walletStore:WalletStore,engine:KasSignerEngine,preferences:AppPreferences)async{regularRefreshes += 1}
 struct NodeContext:Equatable {let network:KaspaNetwork;@MainActor init(_ p:AppPreferences){network=p.network}}
 struct RefreshContext:Equatable{let profileID:UUID;let generation:UInt64;let node:NodeContext}
 enum State:Equatable{case idle,syncing,connected,failed(String)}
 enum RefreshOutcome:Equatable{case obsolete,completed,unchanged,failed(String)}
 var state=State.idle;var snapshot:WalletSyncPayload?
 var activeProfileID:UUID?;var activeProfileGeneration:UInt64=0;var activeNetwork=KaspaNetwork.mainnet
 var walletSyncOverride:((WalletProfile,[String:Any])async throws->WalletSyncPayload)?
 var repairRequests=0
 func preload(profile:WalletProfile){snapshotQueries.cancelAll();committedSnapshotSequence=0;activeProfileGeneration += 1;activeProfileID=profile.id;activeNetwork=KaspaNetwork(rawValue:profile.network)!}
'''+key+context+methods+r'''
 private func scheduleBalanceReconciliation(previous:[WalletUTXO],current:[WalletUTXO],profile:WalletProfile,
  context:RefreshContext,walletStore:WalletStore,engine:KasSignerEngine,preferences:AppPreferences){repairRequests += 1}
}
@MainActor final class TabRefreshEntry {
 let syncService:Service;let walletStore:WalletStore;let engine:KasSignerEngine;let preferences:AppPreferences
 init(_ service:Service,_ wallet:WalletStore,_ engine:KasSignerEngine,_ prefs:AppPreferences){syncService=service;walletStore=wallet;self.engine=engine;preferences=prefs}
'''+wallet_entry+utxo_entry+r'''
}
@main struct Checks {
 static func payload(_ amount:UInt64)->WalletSyncPayload {
  WalletSyncPayload(balance:WalletBalanceInfo(totalSompi:amount,totalKas:Double(amount)/100_000_000,
   utxoCount:amount==0 ? 0:1,fundedAddresses:amount==0 ? 0:1,fundedReceiveIndices:[],fundedChangeIndices:[]),
   utxos:amount==0 ? []:[WalletUTXO(txID:String(repeating:"a",count:64),index:0,amount:amount,scriptPublicKey:[],blockDAAScore:1,covenantID:nil)],
   nodeURL:"wss://fixture.invalid",resolverName:"fixture",syncedAt:Date().timeIntervalSince1970)
 }
 @MainActor static func main() async throws {
  for network in KaspaNetwork.allCases {
   let prefs=AppPreferences();prefs.network=network
   let store=WalletStore(),engine=KasSignerEngine(),service=Service()
   let profile=WalletProfile(name:"Fixture",kpub:"public-fixture",network:network.rawValue,
    receiveAddresses:["known-receive"],changeAddresses:["known-change"],requiresInitialHistorySync:true)
   store.profiles=[profile];store.selectedProfileID=profile.id
   var calls=0
   service.walletSyncOverride={read,_ in calls += 1;precondition(read.receiveAddresses.count==1 && read.changeAddresses.count==1);return payload(100)}
   let incoming=await service.refreshBalance(profile:profile,walletStore:store,engine:engine,preferences:prefs)
   precondition(incoming == .completed && service.snapshot?.balance.totalSompi==100 && service.snapshot?.utxos.count==1)
   precondition(calls==1 && engine.calls==0 && store.profiles[0].requiresInitialHistorySync)
   service.walletSyncOverride={_,_ in calls += 1;return payload(0)}
   let outgoing=await service.refreshBalance(profile:profile,walletStore:store,engine:engine,preferences:prefs)
   precondition(outgoing == .completed && service.snapshot?.balance.totalSompi==0 && service.snapshot?.utxos.isEmpty==true)
   service.walletSyncOverride={_,_ in throw URLError(.notConnectedToInternet)}
   let failed=await service.refreshBalance(profile:profile,walletStore:store,engine:engine,preferences:prefs)
   guard case .failed=failed else{preconditionFailure("Error was hidden")}
   precondition(service.snapshot?.balance.totalSompi==0)
   var pending=profile;pending.requiresInitialDiscovery=true
   let blocked=await service.refreshBalance(profile:pending,walletStore:store,engine:engine,preferences:prefs)
   precondition(blocked == .obsolete && calls==2)
   service.state = .connected
   var continuation:CheckedContinuation<WalletSyncPayload,Never>?
   service.walletSyncOverride={_,_ in await withCheckedContinuation { continuation=$0 }}
   let task=Task{await service.refreshBalance(profile:profile,walletStore:store,engine:engine,preferences:prefs)}
   while continuation==nil{await Task.yield()}
   task.cancel();let cancelled=await task.value
   precondition(cancelled == .obsolete && service.state == .connected)
   continuation?.resume(returning:payload(999));await Task.yield()
   precondition(service.snapshot?.balance.totalSompi==0)
   let entry=TabRefreshEntry(service,store,engine,prefs)
   service.walletSyncOverride={_,_ in calls += 1;return payload(300)}
   await entry.refreshSelectedWallet(force:true)
   precondition(service.snapshot?.balance.totalSompi==300)
   service.walletSyncOverride={_,_ in calls += 1;return payload(400)}
   await entry.refreshUTXOs()
   precondition(service.snapshot?.balance.totalSompi==400 && calls==4 && service.regularRefreshes==0)
   precondition(store.profiles[0].requiresInitialHistorySync && engine.calls==0)
   store.selectedProfileID=nil
   await entry.refreshUTXOs()
   precondition(calls==4)
  }
  print("PASS: production Wallet/UTXOs pull-to-refresh entry points share lightweight reads; incoming/outgoing snapshots, retained cache on failure, unfinished-import protection, preserved history flags, cancellation and no-selection behavior on both networks")
 }
}
'''
p=work/'Checks.swift';p.write_text(source)
subprocess.run(['swiftc',str(root/'KasSigner/Models/WalletProfile.swift'),str(p),'-o',str(work/'checks')],check=True)
subprocess.run([str(work/'checks')],check=True)
print('Artifacts:',work)
