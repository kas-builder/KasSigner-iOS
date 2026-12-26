// Host-only tests of production ordering; no simulator, wallet secrets, or network.
import Foundation
import SwiftUI

enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }

@main struct WalletAccountOrderingChecks {
    static func main() {
        let profiles = [WalletProfile(name: "M1", kpub: "fixture-m1"),
            WalletProfile(name: "T1", kpub: "fixture-t1", network: "testnet-10"),
            WalletProfile(name: "M2", kpub: "fixture-m2"),
            WalletProfile(name: "T2", kpub: "fixture-t2", network: "testnet-10"),
            WalletProfile(name: "M3", kpub: "fixture-m3")]
        var checked = 0
        for network in ["mainnet", "testnet-10"] {
            let visible = profiles.filter { $0.network == network }
            let ids = Set(visible.map(\.id))
            for mask in 0..<(1 << visible.count) {
                let offsets = IndexSet(visible.indices.filter { mask & (1 << $0) != 0 })
                for destination in 0...visible.count {
                    var expected = visible
                    expected.move(fromOffsets: offsets, toOffset: destination)
                    let result = WalletAccountOrdering.reordered(profiles, visibleIDs: ids,
                        from: offsets, to: destination)!
                    precondition(result.filter { $0.network == network } == expected)
                    precondition(Set(result.map(\.id)) == Set(profiles.map(\.id)))
                    for index in profiles.indices where profiles[index].network != network {
                        precondition(result[index] == profiles[index])
                    }
                    checked += 1
                }
            }
            precondition(WalletAccountOrdering.reordered(profiles, visibleIDs: ids,
                from: IndexSet(integer: visible.count), to: 0) == nil)
            precondition(WalletAccountOrdering.reordered(profiles, visibleIDs: ids,
                from: IndexSet(integer: 0), to: -1) == nil)
            precondition(WalletAccountOrdering.reordered(profiles, visibleIDs: ids,
                from: IndexSet(integer: 0), to: visible.count + 1) == nil)
        }
        // Hidden/deleting accounts must remain in place too.
        let ids = Set([profiles[0].id, profiles[4].id])
        let result = WalletAccountOrdering.reordered(profiles, visibleIDs: ids, from: IndexSet(integer: 1), to: 0)!
        precondition(result.map(\.name) == ["M3", "T1", "M2", "T2", "M1"])
        precondition(WalletAccountOrdering.reordered(profiles, visibleIDs: [], from: [], to: 0) == profiles)
        print("Passed \(checked) network-scoped moves, hidden-account preservation, identity/metadata retention, and invalid-index checks")
    }
}
