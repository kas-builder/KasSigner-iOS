import Foundation

private final class WorkerHTTP: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var calls: [String] = []
    private static var pages = 1
    static func setup(pages: Int) { lock.lock(); defer { lock.unlock() }; self.pages=pages;calls=[] }
    static var requests: [String] { lock.lock(); defer { lock.unlock() }; return calls }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let address=request.url!.pathComponents.dropLast().last!
        let before=URLComponents(url:request.url!,resolvingAgainstBaseURL:false)?.queryItems?.first{$0.name=="before"}?.value
        let page=before.flatMap(Int.init).map{10_000-$0+1} ?? 0
        Self.lock.lock();Self.calls.append(request.url!.path);let pages=Self.pages;Self.lock.unlock()
        let rows:[[String:Any]]
        if request.url!.path=="/addresses/active" {
            rows=[]
        } else {
            var reward: [String: Any] = ["transaction_id":"reward-\(address)-\(page)","block_time":10_000-page,
                "subnetwork_id":IndexedTransaction.coinbaseSubnetworkID,
                "is_accepted":true,"accepting_block_blue_score":100,
                "outputs":[["amount":50_000_000_000,"script_public_key_address":address]]]
            if page % 3 == 0 { reward["inputs"] = NSNull() }
            if page % 3 == 1 { reward["inputs"] = [Any]() }
            rows = [reward]
        }
        let headers = request.url!.path=="/addresses/active" || page==pages-1 ? [:] : ["X-Next-Page-Before":String(10_000-page)]
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:200,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:try! JSONSerialization.data(withJSONObject:rows))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@main struct AutomaticHistoryWorkerChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<100 { if condition(){return};try await Task.sleep(for:.milliseconds(100)) }
        preconditionFailure("Automatic history continuation did not complete")
    }
    @MainActor static func main() async throws {
        let config=URLSessionConfiguration.ephemeral;config.protocolClasses=[WorkerHTTP.self]
        let session=URLSession(configuration:config),client=TransactionHistoryClient(session:URLSession(configuration:config),pause:{_ in})
        for network in KaspaNetwork.allCases {
            let root=FileManager.default.temporaryDirectory.appending(path:"WorkerHistory-"+UUID().uuidString)
            let storage=ProtectedWalletStorage(directoryURL:root)
            let address=network.addressPrefix+String(repeating:"q",count:62)
            let profile=WalletProfile(name:"Mining",kpub:"worker-fixture",network:network.rawValue,receiveAddresses:[address],requiresInitialHistorySync:true)
            let wallet=WalletStore(profile,storage:storage),checkpoints=TransactionHistoryCheckpointStore(storage:storage)
            let service=WalletSyncService(profile:profile,client:client,checkpoints:checkpoints)
            precondition(WalletSyncService.RefreshRequest(reason:.activation).historyMode == .incremental)
            WorkerHTTP.setup(pages:105)
            let first=await service.refreshTransactionHistory(profile:profile,walletStore:wallet,force:true,keepProgressVisible:true,mode:.incremental)
            precondition(first == .scheduled && service.hasPendingIncrementalHistory && wallet.transactions.count==6)
            precondition(service.transactionHistoryProgress?.loadedTransactions == 6)
            precondition(service.progressSamples.contains { $0.loadedTransactions == 1 }, "Progress waited until the end of a batch")
            precondition(service.progressSamples.allSatisfy { $0.fraction != nil }, "Initial mining progress returned to an unknown-total spinner")
            service.completeTransactionHistoryReconciliation(profileID:profile.id,walletStore:wallet)
            precondition(wallet.profiles[0].requiresInitialHistorySync)
            service.setHistoryRuntimeActive(false)
            let pausedCount=WorkerHTTP.requests.count
            try await Task.sleep(for:.milliseconds(2200))
            precondition(WorkerHTTP.requests.count==pausedCount,"Backgrounded history kept issuing requests")
            service.setHistoryRuntimeActive(true)
            await service.runOrJoinInitialHistory(profile:wallet.profiles[0],walletStore:wallet)
            try await wait { !service.hasPendingIncrementalHistory && !wallet.profiles[0].requiresInitialHistorySync }
            precondition(wallet.transactions.count==105 && WorkerHTTP.requests.count==105)
            let counts = service.progressSamples.map(\.loadedTransactions)
            precondition(zip(counts, counts.dropFirst()).allSatisfy { $0 <= $1 }, "Transaction count reset between catch-up passes")
            precondition(counts.last == 105)
            precondition(service.progressSamples.allSatisfy { $0.detail.contains("loaded") })
            precondition(WorkerHTTP.requests.allSatisfy{$0.hasSuffix("full-transactions-page")})
            precondition(wallet.transactions.allSatisfy{$0.direction == .received && $0.feeSompi==0 && $0.amountSompi==50_000_000_000})
            let progress=try checkpoints.load(profile:profile)
            precondition(progress.addresses[address]?.coveredThrough==10_000)
            service.setHistoryRuntimeActive(false)

            // A completed wallet's live nudge is background-only and throttled.
            let complete=WalletProfile(name:"Live",kpub:"live-fixture",network:network.rawValue,receiveAddresses:[address])
            let liveWallet=WalletStore(complete,storage:storage)
            let live=WalletSyncService(profile:complete,client:client,checkpoints:checkpoints)
            WorkerHTTP.setup(pages:1)
            live.requestIncrementalHistoryRefresh(profile:complete,walletStore:liveWallet)
            try await wait { liveWallet.transactions.count==1 }
            for _ in 0..<10 { live.requestIncrementalHistoryRefresh(profile:complete,walletStore:liveWallet) }
            try await Task.sleep(for:.milliseconds(200))
            precondition(WorkerHTTP.requests.count==1,"Live nudges bypassed the history cooldown")
            live.setHistoryRuntimeActive(false)
            print("PASS",network.rawValue,"105-page mining catch-up, six-page initial batches, per-page counts without resets, saved continuation, background pause/resume, baseline gate and throttled live nudges")
        }
        session.invalidateAndCancel()
    }
}
