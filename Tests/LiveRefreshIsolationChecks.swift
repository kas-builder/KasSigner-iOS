import Foundation

@main struct LiveRefreshIsolationChecks {
    @MainActor static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Live balance work stalled behind follow-up I/O")
    }
    static func snapshot(_ ids: [String]) -> Snapshot { Snapshot(utxos: ids.map { WalletUTXO(txID: $0) }) }
    @MainActor static func main() async throws {
        for network in ["mainnet", "testnet-10"] {
            let profile = WalletProfile(name: "Isolation", kpub: "public-fixture", network: network)
            let poolRoot = LiveRefreshHarness(profile, initial: snapshot([]))
            poolRoot.syncService.pendingStall.release()
            poolRoot.protectedVaultStore.stall.release()
            var expanded = profile
            expanded.receiveAddresses.append("new-receive")
            poolRoot.walletStore.profiles = [expanded]
            poolRoot.refreshKnownAddressPools()
            expanded.changeAddresses.append("new-change")
            poolRoot.walletStore.profiles = [expanded]
            poolRoot.refreshKnownAddressPools()
            try await wait { poolRoot.syncService.reads == 1 && poolRoot.liveRPCService.pools.count == 1 }
            precondition(poolRoot.liveRPCService.pools == [["new-receive", "new-change"]],
                "Only the latest address pools should replace the subscription")
            poolRoot.scenePhase = .inactive
            poolRoot.refreshKnownAddressPools()
            try await Task.sleep(for: .milliseconds(30))
            precondition(poolRoot.syncService.reads == 1 && poolRoot.liveRPCService.pools.count == 1)
            poolRoot.cancelNotificationRefresh()
            print("PASS \(network): receive/change pool growth updates subscriptions and coalesces lightweight reads; stale pools and background work are ignored")
            let root = LiveRefreshHarness(profile, initial: snapshot(["a"]))
            root.syncService.next = snapshot(["a", "b"])
            root.scheduleNotificationRefresh()
            try await wait { root.syncService.pendingStall.calls == 1 && root.protectedVaultStore.stall.calls == 1 }
            precondition(root.syncService.snapshot!.utxos.map(\.txID) == ["a", "b"])
            // Neither the history lookup nor the vault lookup is released yet.
            root.syncService.next = snapshot(["b", "c"])
            root.scheduleNotificationRefresh()
            try await wait { root.syncService.reads == 2 }
            precondition(root.syncService.snapshot!.utxos.map(\.txID) == ["b", "c"])
            root.syncService.next = snapshot(["c", "d"])
            root.scheduleNotificationRefresh()
            try await wait { root.syncService.reads == 3 }
            precondition(root.syncService.snapshot!.utxos.map(\.txID) == ["c", "d"])
            precondition(root.syncService.pendingStall.calls == 1 && root.protectedVaultStore.stall.calls == 1)
            precondition(root.syncService.incoming == ["b", "c", "d"])
            precondition(root.syncService.removed == ["a:0", "b:0"], "Spent IDs were not saved before slow I/O")
            root.syncService.pendingStall.release()
            root.protectedVaultStore.stall.release()
            try await wait { root.walletStore.reloads == 2 }
            precondition(root.engine.resolved == ["a:0", "b:0"], "Follow-up merging lost spent-output hints")
            precondition(root.syncService.pendingStall.calls == 2 && root.protectedVaultStore.stall.calls == 2)
            // Cancel a queued follow-up by backgrounding; the already-committed
            // latest balance and durable repair IDs must remain available.
            root.syncService.pendingStall.blocked = true
            root.protectedVaultStore.stall.blocked = true
            root.syncService.next = snapshot(["d", "e"])
            root.scheduleNotificationRefresh()
            try await wait { root.syncService.pendingStall.calls == 3 && root.protectedVaultStore.stall.calls == 3 }
            root.syncService.next = snapshot(["e", "f"])
            root.scheduleNotificationRefresh()
            try await wait { root.syncService.reads == 5 }
            root.scenePhase = .inactive
            root.cancelNotificationRefresh()
            root.syncService.pendingStall.release()
            root.protectedVaultStore.stall.release()
            try await Task.sleep(for: .milliseconds(50))
            precondition(root.walletStore.reloads == 2 && root.syncService.pendingStall.calls == 3)
            precondition(root.syncService.snapshot!.utxos.map(\.txID) == ["e", "f"])
            precondition(root.syncService.incoming == ["b", "c", "d", "e", "f"])
            precondition(root.syncService.removed == ["a:0", "b:0", "c:0", "d:0"])
            print("PASS \(network): production live-event handlers commit subsequent balances while indexer/vault checks stall; repair work saves first, follow-ups merge without loss, and background cancellation prevents stale work")
        }
    }
}
