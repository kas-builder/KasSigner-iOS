"""Exercise the actual receipt/session policies with host Swift; no simulator or network."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / 'KasSigner/Views/WalletHomeView.swift').read_text()
a = source.index('    private func presentTestnetBroadcast(transactionID:')
b = source.index('    private func hasSavedTimeLockedFunding(', a)
receipt = source[a:b].replace('private func', 'func', 1)
a = source.index('    private var destinationSession:')
b = source.index('    private let accentColor', a)
session = source[a:b]
fixture = r'''
import Foundation
enum Network { case mainnet, testnet10 }
struct Preferences { var network: Network }
struct Profile { let id: UUID; let isTangemWallet: Bool }
struct SendSession: Equatable { let id: UUID; let profileID: UUID }
struct TestnetBroadcastReceipt { let transactionID: String }
final class Store {
    var selectedProfile: Profile?
    var live: SendSession?
    func sendSession(id: UUID, profileID: UUID) -> SendSession? {
        guard let live, live.id == id, live.profileID == profileID else { return nil }
        return live
    }
}
final class Harness {
    var preferences = Preferences(network: .mainnet)
    let walletStore = Store()
    var profile = Profile(id: UUID(), isTangemWallet: true)
    var activeSessionID: UUID?
    var activeSession: SendSession?
    var testnetBroadcastReceipt: TestnetBroadcastReceipt?
    func resolvedSession() -> SendSession? { destinationSession }
'''
fixture += receipt + session + r'''
}
@main struct Checks {
    static func main() {
        for (network,tangem,expected) in [(Network.mainnet,true,true),(.mainnet,false,false),(.testnet10,false,true),(.testnet10,true,true)] {
            let h=Harness(); h.preferences.network=network
            h.walletStore.selectedProfile=Profile(id:UUID(),isTangemWallet:tangem)
            h.presentTestnetBroadcast(transactionID:"synthetic-tx")
            precondition((h.testnetBroadcastReceipt?.transactionID == "synthetic-tx") == expected)
        }
        let h=Harness(); let id=UUID()
        let valid=SendSession(id:id,profileID:h.profile.id)
        h.activeSessionID=id; h.activeSession=valid; h.walletStore.live=valid
        precondition(h.resolvedSession()==valid)
        h.walletStore.live=nil // recordBroadcastedTransaction clears the live session.
        precondition(h.resolvedSession()==valid) // Receipt can complete without a blank destination.
        h.activeSession=SendSession(id:id,profileID:UUID())
        precondition(h.resolvedSession()==nil)
        h.activeSession=SendSession(id:UUID(),profileID:h.profile.id)
        precondition(h.resolvedSession()==nil)
        h.activeSession=valid; h.profile=Profile(id:h.profile.id,isTangemWallet:false)
        precondition(h.resolvedSession()==nil) // Legacy M5/Hot Wallet fallback remains unchanged.
        h.walletStore.live=valid
        precondition(h.resolvedSession()==valid)
        print("PASS: Mainnet Tangem receipt is presented; existing Testnet/M5 routes are preserved; matching Tangem session survives broadcast cleanup; stale/foreign sessions are rejected")
    }
}
'''
with tempfile.TemporaryDirectory(prefix='kassigner-receipt-check-', dir='/private/tmp') as directory:
    path=Path(directory); (path/'Checks.swift').write_text(fixture)
    subprocess.run(['swiftc','-parse-as-library',str(path/'Checks.swift'),'-o',str(path/'checks')],check=True)
    subprocess.run([str(path/'checks')],check=True)
