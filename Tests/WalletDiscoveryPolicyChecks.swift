import Foundation

// Compile with the production RefreshReason declaration extracted from WalletSyncService.
@main struct WalletDiscoveryPolicyChecks {
    static func main() {
        let routine: [WalletSyncService.RefreshReason] = [
            .activation, .scheduled, .connectivityRestored, .liveNotification,
            .postBroadcast, .nodeSettingsChanged, .transactionValidation, .feeEstimate, .historyScreen
        ]
        for reason in routine { precondition(!reason.permitsDeepDiscovery) }
        for reason in [WalletSyncService.RefreshReason.manual, .importRetry, .historicalDiscovery] {
            precondition(reason.permitsDeepDiscovery)
        }
        for reason in [WalletSyncService.RefreshReason.liveNotification, .postBroadcast, .connectivityRestored] {
            precondition(reason.needsFreshPass, "Live updates must still require a fresh node response")
        }
        print("PASS: routine discovery blocked; explicit/import discovery retained; live freshness retained")
    }
}
