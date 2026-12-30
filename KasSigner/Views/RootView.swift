import SwiftUI
import UIKit

struct SubtlePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.82 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct KasSignerLoadingView: View {
    var size: CGFloat = 22
    var lineWidth: CGFloat = 3

    @State private var isRotating = false

    private let teal = Color(red: 0.18, green: 0.68, blue: 0.62)

    var body: some View {
        Circle()
            .trim(from: 0.08, to: 0.82)
            .stroke(
                teal,
                style: StrokeStyle(
                    lineWidth: lineWidth,
                    lineCap: .round
                )
            )
            .frame(width: size, height: size)
            .rotationEffect(.degrees(isRotating ? 360 : 0))
            .animation(
                .linear(duration: 0.7)
                    .repeatForever(autoreverses: false),
                value: isRotating
            )
            .onAppear {
                isRotating = true
            }
            .accessibilityLabel("Loading")
    }
}

struct AccountDiscoveryLoadingView: View {
    let progress: Double
    let detail: String

    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 18) {
                Image(systemName: "wallet.pass.fill")
                    .font(.system(size: 42, weight: .semibold))
                    .foregroundStyle(teal)

                Text("Running address discovery…")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)

                ProgressView(value: progress)
                    .tint(teal)
                    .frame(maxWidth: 300)
                    .animation(.linear(duration: 0.12), value: progress)

                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
                    .lineLimit(3, reservesSpace: true)
                    .frame(maxWidth: 340)
            }
            .padding(28)
        }
        .accessibilityElement(children: .contain)
    }
}

@MainActor
final class AccountSwitchPresentationModel: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var progress = 0.0
    @Published private(set) var detail = "Preparing address discovery…"

    private var workCompleted = false
    private var presentationTask: Task<Void, Never>?

    func start() {
        presentationTask?.cancel()
        isVisible = true
        progress = 0
        detail = "Preparing address discovery…"
        workCompleted = false
        presentationTask = Task { @MainActor [weak self] in
            let startedAt = Date()
            while !Task.isCancelled, let self {
                let elapsed = Date().timeIntervalSince(startedAt)
                self.progress = min(0.9, elapsed * 0.9)
                if self.workCompleted, elapsed >= 1 {
                    self.progress = 1
                    self.isVisible = false
                    self.presentationTask = nil
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func update(_ discoveryProgress: WalletSyncService.DiscoveryProgress) {
        guard isVisible else { return }
        detail = discoveryProgress.detail
    }

    func complete() {
        guard isVisible else { return }
        workCompleted = true
    }

    func fail(_ message: String) {
        guard isVisible else { return }
        detail = message
        workCompleted = true
    }
}

struct AccountSwitchLoadingView: View {
    let progress: Double
    let detail: String

    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView(value: progress)
                    .tint(teal)
                    .frame(maxWidth: 260)

                Text("Switching account")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)

                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
            }
            .padding(28)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Switching account. \(detail)")
    }
}

@MainActor
final class NetworkSwitchPresentationModel: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var progress = 0.0
    @Published private(set) var title = "Switching to Mainnet"

    private var presentationTask: Task<Void, Never>?

    func start(switchingTo network: KaspaNetwork) {
        presentationTask?.cancel()
        title = "Switching to \(network.title)"
        progress = 0
        isVisible = true

        presentationTask = Task { @MainActor [weak self] in
            let duration: TimeInterval = 1
            let startedAt = Date()

            while !Task.isCancelled,
                  let self {
                let elapsed = Date().timeIntervalSince(startedAt)
                self.progress = min(1, elapsed / duration)

                guard elapsed < duration else {
                    self.isVisible = false
                    self.presentationTask = nil
                    return
                }

                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

struct NetworkSwitchLoadingView: View {
    let progress: Double
    let title: String

    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 18) {
                ProgressView(value: progress)
                    .tint(teal)
                    .frame(maxWidth: 260)

                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .padding(28)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }
}

@MainActor
final class AccountDiscoveryPresentationModel: ObservableObject {
    @Published private(set) var isVisible = false
    @Published private(set) var progress = 0.04
    @Published private(set) var detail = "Preparing account discovery…"

    private var startedAt: Date?
    private var workCompletedAt: Date?
    private var presentationTask: Task<Void, Never>?

    func start() {
        guard !isVisible else { return }

        isVisible = true
        progress = 0.04
        detail = "Validating account…"
        startedAt = Date()
        workCompletedAt = nil

        presentationTask?.cancel()
        presentationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled,
                  let self,
                  let startedAt = self.startedAt {
                let elapsed = Date().timeIntervalSince(startedAt)
                self.progress = min(0.92, 0.04 + (elapsed / 2) * 0.88)
                if self.workCompletedAt != nil, elapsed >= 2 {
                    self.finish()
                    return
                }

                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func updateDetail(_ detail: String) {
        guard isVisible, workCompletedAt == nil else { return }
        self.detail = detail
    }

    func complete() {
        guard isVisible, workCompletedAt == nil else { return }
        workCompletedAt = Date()
    }

    func cancel() {
        presentationTask?.cancel()
        finish()
    }

    private func finish() {
        presentationTask = nil
        isVisible = false
        progress = 1
        startedAt = nil
        workCompletedAt = nil
    }
}

struct RootView: View {
    private typealias Tab = AppTab

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var liveRPCService: KaspaLiveRPCService
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var discoveryPresentation =
        AccountDiscoveryPresentationModel()
    @StateObject private var accountSwitchPresentation =
        AccountSwitchPresentationModel()
    @StateObject private var networkSwitchPresentation =
        NetworkSwitchPresentationModel()

    @State private var selectedTab: Tab = .wallet
    @State private var showingAddWallet = false
    @State private var pendingTangemWarningID: UUID?
    @State private var notificationRefreshTask: Task<Void, Never>?
    @State private var notificationRefreshReasons = Set<WalletSyncService.RefreshReason>()
    @State private var notificationRefreshID: UUID?
    @State private var notificationRefreshContext: WalletSyncService.RefreshContext?
    @State private var activationRefreshPolicy = WalletSyncService.ActivationRefreshPolicy()
    private struct LifecycleRefreshKey: Equatable {
        let context: WalletSyncService.RefreshContext
        let receive: [String]
        let change: [String]
        let recovery: UInt64
    }
    @StateObject private var lifecycleRefresh = WalletLifecycleRefreshCoordinator<LifecycleRefreshKey>()
    @StateObject private var notificationFollowUp = WalletFollowUpCoordinator<WalletSyncService.RefreshContext, [String: WalletUTXO]>()
    @State private var connectivityRecovery: UInt64 = 0
    @State private var completedConnectivityRecovery: UInt64 = 0

    // Recreate the complete tab container when the account context changes.
    // Resetting individual NavigationStacks inside a retained TabView can leave
    // UIKit navigation items attached to the previous navigation bar.
    // Shared stores and saved preferences keep their existing identity.
    private var tabNavigationContext: String {
        "\(preferences.network.rawValue)-\(walletStore.selectedProfileID?.uuidString ?? "no-profile")"
    }

    private var tabs: some View {
        TabView(selection: $selectedTab) {
            ForEach(preferences.tabOrder) { tab in
                tabContent(tab)
                    .tag(tab)
                    .tabItem { Label(tab.title, systemImage: tab.systemImage) }
            }
        }
        .id(tabNavigationContext)
    }

    @ViewBuilder
    private func tabContent(_ tab: AppTab) -> some View {
        switch tab {
        case .wallet:
            WalletHomeView()
        case .activity:
            ActivityView(onRetryInitialHistory: {
                if let profile = walletStore.selectedProfile,
                   await syncService.retryInitialHistoryPersistenceIfNeeded(
                       profile: profile,
                       walletStore: walletStore
                   ) {
                    return
                }
                await refreshAfterLaunchOrActivation()
            })
        case .portfolio:
            PortfolioView()
        case .utxos:
            UTXOsView()
        case .settings:
            SettingsView { profile in
                selectWallet(profile)
            }
        }
    }

    private var presentedTabs: some View {
        tabs
        .disabled(
            isInitialDiscoveryBlocking
                || discoveryPresentation.isVisible
                || accountSwitchPresentation.isVisible
                || networkSwitchPresentation.isVisible
        )
        .environmentObject(discoveryPresentation)
        .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
        .background {
            WalletTabContextMenu(
                tabOrder: preferences.tabOrder,
                profiles: walletStore.activeProfiles,
                selectedProfileID: walletStore.selectedProfileID,
                selectedNetwork: preferences.network,
                onSelect: selectWallet,
                onSelectNetwork: { preferences.network = $0 },
                onAddWallet: {
                    selectedTab = .wallet
                    showingAddWallet = true
                }
            )
        }
        .sheet(isPresented: $showingAddWallet) {
            AddWalletView()
                .environmentObject(discoveryPresentation)
        }
        .alert(
            "Wallet Discovery Notice",
            isPresented: Binding(
                get: {
                    syncService.discoveryNotice != nil
                        && !isInitialDiscoveryBlocking
                },
                set: { isPresented in
                    if !isPresented {
                        syncService.clearDiscoveryNotice()
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                syncService.clearDiscoveryNotice()
            }
        } message: {
            Text(syncService.discoveryNotice ?? "")
        }
        .alert(
            "Experimental Tangem Support",
            isPresented: Binding(
                get: {
                    pendingTangemWarningID != nil
                        && walletStore.selectedProfileID == pendingTangemWarningID
                        && selectedTab == .wallet
                        && scenePhase == .active
                        && !isInitialDiscoveryBlocking
                        && !discoveryPresentation.isVisible
                        && !accountSwitchPresentation.isVisible
                        && !networkSwitchPresentation.isVisible
                        && !showingAddWallet
                },
                set: { if !$0 { pendingTangemWarningID = nil } }
            )
        ) {
            Button("I Understand") { pendingTangemWarningID = nil }
        } message: {
            Text("Tangem support is experimental and unaudited. It may lag behind the latest app changes. Use this account only for testing and avoid keeping meaningful funds in it.")
        }
        .alert(
            "Account Storage",
            isPresented: Binding(
                get: { walletStore.walletStorageAlert != nil },
                set: { if !$0 { walletStore.walletStorageAlert = nil } }
            )
        ) {
            Button("OK", role: .cancel) { walletStore.walletStorageAlert = nil }
        } message: {
            Text(walletStore.walletStorageAlert ?? "")
        }
        .alert(
            "Label and UTXO badge storage",
            isPresented: Binding(
                get: { coinControlStore.persistenceAlert != nil },
                set: { if !$0 { coinControlStore.persistenceAlert = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                coinControlStore.persistenceAlert = nil
            }
        } message: {
            Text(coinControlStore.persistenceAlert ?? "")
        }
        .overlay {
            GeometryReader { proxy in
                if let message = copyFeedbackCenter.message {
                    VStack {
                        Spacer()
                        HStack(spacing: 7) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(message)
                                .foregroundStyle(.primary)
                        }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .shadow(radius: 8, y: 3)
                            .padding(.bottom, proxy.safeAreaInsets.bottom + 58)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                            .accessibilityAddTraits(.isStaticText)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .allowsHitTesting(false)
        }
        .overlay {
            // Present one loading screen at a time; discovery owns its bar
            // through completion, including its minimum display interval.
            if isInitialDiscoveryBlocking || discoveryPresentation.isVisible {
                initialDiscoveryOverlay
            } else if networkSwitchPresentation.isVisible {
                NetworkSwitchLoadingView(
                    progress: networkSwitchPresentation.progress,
                    title: networkSwitchPresentation.title
                )
            } else if accountSwitchPresentation.isVisible {
                AccountSwitchLoadingView(
                    progress: accountSwitchPresentation.progress,
                    detail: accountSwitchPresentation.detail
                )
            }
        }
    }

    var body: some View {
        addressAwareTabs
        .onAppear {
            preferences.migrateExistingWallets(walletStore.profiles)
            if walletStore.walletStorageAlert == nil, !walletStore.prepareTestnetHistoryUpgrade() {
                preferences.persistenceAlert = "Testnet history setup could not be saved. Check device storage and reopen the app."
            }
            walletStore.activateNetwork(preferences.network)
            preferences.activate(walletStore.selectedProfile)
            syncService.preload(profile: walletStore.selectedProfile)
            coinControlStore.activate(profile: walletStore.selectedProfile)
            applyDefaultKYCStatuses()
            if isInitialDiscoveryBlocking {
                discoveryPresentation.start()
            }
        }
        .onChange(of: walletStore.selectedProfileID) { _, profileID in
            cancelNotificationRefresh()
            liveRPCService.reset()
            selectedTab = .wallet
            syncService.preload(profile: walletStore.selectedProfile)
            preferences.activate(walletStore.selectedProfile)
            coinControlStore.activate(profile: walletStore.selectedProfile)
            applyDefaultKYCStatuses()
        }
        .onChange(of: preferences.network) { _, network in
            cancelNotificationRefresh()
            networkSwitchPresentation.start(switchingTo: network)
            liveRPCService.reset()
            walletStore.activateNetwork(network)
            syncService.preload(profile: walletStore.selectedProfile)
            selectedTab = .wallet
        }
        .onChange(of: WalletSyncService.NodeContext(preferences)) { previous, current in
            guard previous.network == current.network else { return }
            cancelNotificationRefresh()
            liveRPCService.reset()
            syncService.preload(profile: walletStore.selectedProfile, invalidateCurrent: true)
        }
        .onChange(of: scenePhase) { _, phase in
            syncService.setHistoryRuntimeActive(phase == .active)
            if phase != .active {
                cancelNotificationRefresh()
                lifecycleRefresh.cancel()
            }
        }
        .onChange(of: preferences.utxoCardDefault) { _, _ in
            applyDefaultKYCStatuses()
        }
        .onChange(of: syncService.state) { _, state in
            guard accountSwitchPresentation.isVisible else { return }
            switch state {
            case .connected:
                accountSwitchPresentation.complete()
            case .failed(let message):
                accountSwitchPresentation.fail(message)
            case .idle, .syncing:
                break
            }
        }
        .onChange(of: isInitialDiscoveryBlocking) { wasBlocking, isBlocking in
            if isBlocking {
                discoveryPresentation.start()
            } else if wasBlocking {
                discoveryPresentation.complete()
            }
        }
        .onChange(of: tangemDiscoveryAccountID) { previousID, discoveryID in
            guard let previousID, discoveryID == nil,
                  let profile = walletStore.selectedProfile,
                  profile.id == previousID, profile.isTangemWallet,
                  !profile.requiresInitialDiscovery else { return }
            selectedTab = .wallet
            pendingTangemWarningID = profile.id
        }
        .onChange(of: syncService.initialDiscoveryProgress) { _, progress in
            guard let progress else { return }
            if isInitialDiscoveryBlocking || discoveryPresentation.isVisible {
                discoveryPresentation.updateDetail(progress.detail)
            } else {
                accountSwitchPresentation.update(progress)
            }
        }
        .task(id: launchRefreshTaskID) {
            await refreshAfterLaunchOrActivation()
        }
        .task(id: "testnet-balance-\(launchRefreshTaskID)") {
            await periodicallyRefreshVaultBalances()
        }
        .task(id: "confirmations-\(launchRefreshTaskID)") {
            await periodicallyResolveConfirmations()
        }
        .onChange(of: liveRPCService.notificationVersion) { _, _ in
            scheduleNotificationRefresh()
        }
        .onChange(of: engine.rpcNotificationVersion) { _, _ in
            scheduleNotificationRefresh()
        }
        .onChange(of: syncService.snapshot) { _, snapshot in
            guard let snapshot,
                  let profile = walletStore.selectedProfile,
                  !profile.requiresInitialDiscovery,
                  let context = syncService.refreshContext(profile: profile, preferences: preferences) else { return }
            applyDefaultKYCStatuses()
            Task {
                guard isRefreshCurrent(context) else { return }
                await liveRPCService.configure(
                    profile: profile,
                    nodeURL: snapshot.nodeURL,
                    engine: engine,
                    additionalAddresses: protectedVaultStore.watchedAddresses(for: profile.id)
                )
            }
        }
        .onChange(of: protectedVaultStore.watchedAddresses(for: walletStore.selectedProfileID)) { _, _ in
            guard let profile = walletStore.selectedProfile,
                  let snapshot = syncService.snapshot,
                  !profile.requiresInitialDiscovery,
                  let context = syncService.refreshContext(profile: profile, preferences: preferences) else { return }
            Task {
                guard isRefreshCurrent(context) else { return }
                await liveRPCService.configure(
                    profile: profile,
                    nodeURL: snapshot.nodeURL,
                    engine: engine,
                    additionalAddresses: protectedVaultStore.watchedAddresses(for: profile.id)
                )
                guard isRefreshCurrent(context) else { return }
                await protectedVaultStore.refreshAllOnChain(
                    profileID: profile.id,
                    engine: engine,
                    preferences: preferences,
                    isCurrent: { isRefreshCurrent(context) }
                )
            }
        }
        .onChange(of: syncService.isNetworkAvailable) { wasAvailable, isAvailable in
            if !wasAvailable && isAvailable { connectivityRecovery &+= 1 }
            if !isAvailable { lifecycleRefresh.cancel() }
            Task {
                await liveRPCService.setNetworkAvailable(
                    isAvailable,
                    engine: engine
                )

                guard !wasAvailable,
                      isAvailable,
                      scenePhase == .active,
                      syncService.isNetworkAvailable,
                      let profile = walletStore.selectedProfile,
                      syncService.refreshContext(profile: profile, preferences: preferences) != nil else { return }
                await refreshAfterLaunchOrActivation()
            }
        }
        .onDisappear {
            cancelNotificationRefresh()
            lifecycleRefresh.cancel()
        }
    }

    private var knownAddressPools: [[String]] {
        [walletStore.selectedProfile?.receiveAddresses ?? [],
         walletStore.selectedProfile?.changeAddresses ?? []]
    }

    private var addressAwareTabs: some View {
        presentedTabs.onChange(of: knownAddressPools) { _, _ in
            refreshKnownAddressPools()
        }
    }

    private func refreshKnownAddressPools() {
        guard let profile = walletStore.selectedProfile,
              let snapshot = syncService.snapshot,
              !profile.requiresInitialDiscovery,
              let context = syncService.refreshContext(profile: profile, preferences: preferences),
              isRefreshCurrent(context) else { return }
        // Pool growth uses the same coalesced node lane as incoming events.
        // Subscription acknowledgement also requests a catch-up snapshot.
        scheduleNotificationRefresh()
        Task {
            guard isRefreshCurrent(context),
                  walletStore.selectedProfile?.receiveAddresses == profile.receiveAddresses,
                  walletStore.selectedProfile?.changeAddresses == profile.changeAddresses else { return }
            await liveRPCService.configure(
                profile: profile,
                nodeURL: snapshot.nodeURL,
                engine: engine,
                additionalAddresses: protectedVaultStore.watchedAddresses(for: profile.id)
            )
        }
    }

    private var tangemDiscoveryAccountID: UUID? {
        guard let profile = walletStore.selectedProfile,
              profile.isTangemWallet, profile.requiresInitialDiscovery else { return nil }
        return profile.id
    }

    private var isInitialDiscoveryBlocking: Bool {
        walletStore.selectedProfile?.requiresInitialDiscovery == true
    }

    private func applyDefaultKYCStatuses() {
        guard let profile = walletStore.selectedProfile,
              preferences.activeWalletIdentity == profile.stableIdentity,
              syncService.snapshotProfileID == profile.id,
              let snapshot = syncService.snapshot else { return }
        coinControlStore.activate(profile: walletStore.selectedProfile)
        coinControlStore.applyDefaultKYCStatus(
            to: snapshot.utxos,
            defaultStatus: preferences.utxoCardDefault.badgeStatus
        )
    }

    @ViewBuilder
    private var initialDiscoveryOverlay: some View {
        if let error = syncService.initialDiscoveryError {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 18) {
                    Image(systemName: "wallet.pass.fill")
                        .font(.system(size: 42, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                    Text("Wallet discovery paused")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.68))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                    Button("Retry Discovery") {
                        retryInitialDiscovery()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.20, green: 0.62, blue: 0.57))

                    Button("Cancel Import", role: .destructive) {
                        cancelInitialDiscoveryImport()
                    }
                }
                .padding(28)
            }
            .accessibilityElement(children: .contain)
        } else {
            AccountDiscoveryLoadingView(
                progress: discoveryPresentation.progress,
                detail: discoveryPresentation.detail
            )
        }
    }

    private func cancelInitialDiscoveryImport() {
        if walletStore.pendingImportedProfile != nil {
            discoveryPresentation.cancel()
            syncService.reset()
            walletStore.discardPendingImport()
            return
        }
        guard let profile = walletStore.selectedProfile,
              profile.network == "testnet-10", profile.requiresInitialDiscovery,
              coinControlStore.prepareForRemoval(profile) else { return }
        guard protectedVaultStore.registerWallet(profile) else {
            coinControlStore.persistenceAlert = "Vault records could not be preserved. Import cancellation was stopped; check device storage and retry."
            return
        }
        let result = walletStore.deleteAccount(profileID: profile.id) { id in
            WalletSnapshotCache.shared.remove(profileID: id)
            coinControlStore.removeProfileSession(profileID: id)
        }
        if result == .deleted || walletStore.selectedProfile?.id != profile.id {
            syncService.reset()
            discoveryPresentation.cancel()
        }
        if result != .deleted {
            coinControlStore.persistenceAlert = walletStore.accountDeletionRecoveryMessage
                ?? "The import could not be canceled. Check device storage and retry."
        }
    }

    private func retryInitialDiscovery() {
        guard let profile = walletStore.selectedProfile else { return }
        Task {
            await syncService.refresh(
                .init(reason: .importRetry, work: [.wallet], retryInitialDiscoveryWhenOffline: true,
                      addressDiscoveryPolicy: .comprehensive),
                profile: profile,
                walletStore: walletStore,
                engine: engine,
                preferences: preferences
            )
            guard !Task.isCancelled,
                  walletStore.selectedProfileID == profile.id,
                  walletStore.selectedProfile?.requiresInitialDiscovery == false else { return }
            await refreshAfterLaunchOrActivation()
        }
    }

    private func selectWallet(_ profile: WalletProfile) {
        let isChangingAccount = walletStore.selectedProfileID != profile.id
        cancelNotificationRefresh()
        walletStore.selectedProfileID = profile.id
        walletStore.reloadCachedTransactions(profileID: profile.id)
        syncService.preload(profile: profile)
        selectedTab = .wallet
        if isChangingAccount {
            accountSwitchPresentation.start()
        }
    }

    private var launchRefreshTaskID: String {
        let profileID = walletStore.selectedProfileID?.uuidString ?? "no-profile"
        let phase = scenePhase == .active ? "active" : "inactive"
        return "\(walletStore.activeNetwork.rawValue)-\(profileID)-\(phase)-\(syncService.activeProfileGeneration)"
    }

    private func refreshAfterLaunchOrActivation() async {
        let isActive = scenePhase == .active
        syncService.setHistoryRuntimeActive(isActive)
        await engine.setRuntimeActive(isActive)
        guard !Task.isCancelled, (scenePhase == .active) == isActive else { return }
        await liveRPCService.setRuntimeActive(isActive, engine: engine)

        guard isActive, scenePhase == .active,
              let profile = walletStore.selectedProfile,
              let context = syncService.refreshContext(profile: profile, preferences: preferences) else { return }
        let key = LifecycleRefreshKey(context: context, receive: profile.receiveAddresses,
                                      change: profile.changeAddresses, recovery: connectivityRecovery)
        let recentSnapshot = syncService.snapshot.map {
            let age = Date().timeIntervalSince1970 - $0.syncedAt
            return age >= 0 && age < 15
        } ?? false
        let recovering = completedConnectivityRecovery != key.recovery
        let mayReuse = !recovering && syncService.isNetworkAvailable
            && recentSnapshot && syncService.state == .connected
            && syncService.transactionHistoryError == nil
            && !syncService.hasPendingIncrementalHistory
            && !profile.requiresInitialDiscovery && !profile.requiresInitialHistorySync
        _ = await lifecycleRefresh.run(key: key, allowRecentReuse: mayReuse) {
            let succeeded = await performLifecycleRefresh(profile: profile, context: context, reconnecting: recovering)
            if succeeded, isRefreshCurrent(context), connectivityRecovery == key.recovery {
                completedConnectivityRecovery = key.recovery
            }
            return succeeded
        }
    }

    private func performLifecycleRefresh(profile: WalletProfile,
                                         context: WalletSyncService.RefreshContext,
                                         reconnecting: Bool) async -> Bool {
        guard isRefreshCurrent(context) else { return false }
        var completedReconciliation = false

        defer {
            if isRefreshCurrent(context) {
                syncService.completeTransactionHistoryReconciliation(
                    profileID: profile.id, walletStore: walletStore,
                    allowInitialReveal: completedReconciliation
                )
            }
        }

        engine.startIfNeeded()

        // Let the first frame and tab bar become interactive before any
        // WebKit or network synchronization work begins under Xcode.
        try? await Task.sleep(for: .milliseconds(0))
        guard isRefreshCurrent(context) else { return false }

        // Start vault checks alongside wallet synchronization. List/detail callers
        // join the existing account/per-vault coordinator rather than racing it.
        async let vaultRefresh: Void = refreshVaults(profile: profile, context: context)
        let previousUTXOs = syncService.snapshot?.utxos ?? []
        let previousOutpoints = Set(previousUTXOs.map(\.id))
        let refreshResult = await syncService.refresh(
            activationRefreshPolicy.request(profile: profile, context: context, reconnecting: reconnecting),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences,
            onWalletReady: {
                guard isRefreshCurrent(context) else { return }
                accountSwitchPresentation.complete()
            }
        )
        guard isRefreshCurrent(context) else { return false }
        if walletStore.selectedProfileID == profile.id {
            switch refreshResult[.wallet] {
            case .completed, .unchanged:
                if refreshResult.walletSnapshot != nil { accountSwitchPresentation.complete() }
            case .failed(let message):
                accountSwitchPresentation.fail(message)
            default:
                break
            }
        }

        guard isRefreshCurrent(context),
              let completedSnapshot = syncService.completedWalletSnapshot(from: refreshResult,
                  walletStore: walletStore, preferences: preferences) else { return false }

        let currentUTXOs = completedSnapshot.utxos
        let currentOutpoints = Set(currentUTXOs.map(\.id))
        let removedOutpoints = previousOutpoints.subtracting(currentOutpoints)
        let addedUTXOs = currentUTXOs.filter {
            !previousOutpoints.contains($0.id)
        }
        syncService.saveTargetedReconciliation(ids: addedUTXOs.map(\.txID), outpoints: removedOutpoints,
            profile: profile, walletStore: walletStore)
        if removedOutpoints.isEmpty {
            walletStore.recordObservedUTXOTransactions(
                profileID: profile.id,
                addedUTXOs: addedUTXOs
            )
        }
        let currentProfile = walletStore.profiles.first(where: { $0.id == profile.id })
            ?? profile
        await syncService.reconcilePendingTransactions(
            profile: currentProfile,
            walletStore: walletStore
        )
        guard isRefreshCurrent(context) else { return false }
        await syncService.reconcileTransactionIDs(
            addedUTXOs.map(\.txID),
            profile: currentProfile,
            walletStore: walletStore
        )
        guard isRefreshCurrent(context) else { return false }
        if !removedOutpoints.isEmpty {
            let spentAddresses = (try? await engine.addressesOwningUTXOs(
               previousUTXOs.filter { removedOutpoints.contains($0.id) },
               profile: currentProfile
           )) ?? []
            guard isRefreshCurrent(context) else { return false }
            await syncService.reconcileRecentOutgoingTransactions(
                removedOutpointIDs: removedOutpoints,
                addresses: spentAddresses,
                profile: currentProfile,
                walletStore: walletStore
            )
        }
        guard isRefreshCurrent(context) else { return false }
        await syncService.reconcileRecentOutgoingTransactions(
            addresses: [],
            profile: currentProfile,
            walletStore: walletStore
        )
        guard isRefreshCurrent(context) else { return false }
        await syncService.reconcileTransactionsObservedByOtherWallets(
            profile: currentProfile,
            walletStore: walletStore
        )
        guard isRefreshCurrent(context) else { return false }
        walletStore.reloadCachedTransactions(profileID: profile.id)
        await vaultRefresh
        guard isRefreshCurrent(context) else { return false }
        await refreshConfirmationScoreIfNeeded(force: true)

        guard isRefreshCurrent(context) else { return false }
        if let snapshot = syncService.snapshot,
           let currentProfile = walletStore.selectedProfile {
            await liveRPCService.configure(
                profile: currentProfile,
                nodeURL: snapshot.nodeURL,
                engine: engine,
                additionalAddresses: protectedVaultStore.watchedAddresses(for: currentProfile.id)
            )
        }
        completedReconciliation = isRefreshCurrent(context)
        return completedReconciliation && syncService.state == .connected
    }

    private func refreshConfirmationScoreIfNeeded(
        force: Bool = false
    ) async {
        guard let profile = walletStore.selectedProfile else { return }
        let profileID = profile.id
        let needsUpdates = walletStore.transactions.contains {
            $0.profileID == profileID
                && $0.needsConfirmationUpdates(
                    currentBlueScore: syncService.virtualBlueScore
                )
        }
        guard force || needsUpdates else { return }
        await syncService.refresh(
            .init(reason: .scheduled, work: [.confirmationScore], force: force),
            profile: profile, walletStore: walletStore, engine: engine, preferences: preferences
        )
    }

    private func periodicallyRefreshVaultBalances() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            guard scenePhase == .active,
                  let profile = walletStore.selectedProfile,
                  profile.network == preferences.network.rawValue,
                  (preferences.network == .testnet10 || !protectedVaultStore.watchedAddresses(for: profile.id).isEmpty),
                  syncService.isNetworkAvailable else { continue }
            if let syncedAt = syncService.snapshot?.syncedAt,
               Date().timeIntervalSince1970 - syncedAt < 30 {
                continue
            }
            scheduleNotificationRefresh(reason: .scheduled)
        }
    }

    private func isRefreshCurrent(_ context: WalletSyncService.RefreshContext) -> Bool {
        scenePhase == .active && syncService.isCurrent(context, walletStore: walletStore, preferences: preferences)
    }

    private func cancelNotificationRefresh() {
        notificationFollowUp.cancel()
        notificationRefreshTask?.cancel()
        notificationRefreshTask = nil
        notificationRefreshID = nil
        notificationRefreshContext = nil
        notificationRefreshReasons.removeAll()
    }

    private func scheduleNotificationRefresh(reason: WalletSyncService.RefreshReason = .liveNotification) {
        guard scenePhase == .active, let profile = walletStore.selectedProfile,
              !profile.requiresInitialHistorySync,
              let context = syncService.refreshContext(profile: profile, preferences: preferences) else { return }
        if let notificationRefreshContext, notificationRefreshContext != context { cancelNotificationRefresh() }
        notificationRefreshReasons.insert(reason)
        guard notificationRefreshTask == nil else { return }
        let runID = UUID()
        notificationRefreshID = runID
        notificationRefreshContext = context
        notificationRefreshTask = Task { @MainActor in
            defer {
                // A canceled old task must never clear its replacement's work.
                if notificationRefreshID == runID {
                    notificationRefreshTask = nil
                    notificationRefreshID = nil
                    notificationRefreshContext = nil
                    notificationRefreshReasons.removeAll()
                }
            }
            while isRefreshCurrent(context), notificationRefreshID == runID {
                try? await Task.sleep(for: .milliseconds(500))
                guard isRefreshCurrent(context), notificationRefreshID == runID else { return }
                let batchReason = notificationRefreshReasons.first(where: \.needsFreshPass) ?? .scheduled
                notificationRefreshReasons.removeAll()
                await performNotificationRefresh(context: context, reason: batchReason)
                guard isRefreshCurrent(context), !notificationRefreshReasons.isEmpty else { return }
            }
        }
    }

    private func performNotificationRefresh(
        context: WalletSyncService.RefreshContext,
        reason: WalletSyncService.RefreshReason
    ) async {
        let profileID = context.profileID
        // The coordinator owns the follow-up freshness boundary; callers await
        // their pass directly instead of polling global synchronization state.
        guard isRefreshCurrent(context),
              walletStore.selectedProfileID == profileID,
              let profile = walletStore.selectedProfile,
              !profile.requiresInitialHistorySync
        else {
            return
        }

        let previousUTXOs = syncService.snapshot?.utxos ?? []
        let previousOutpoints = Set(previousUTXOs.map(\.id))

        let refreshResult = await syncService.refresh(
            .init(reason: reason, work: [.wallet]),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        guard isRefreshCurrent(context),
              let completedSnapshot = syncService.completedWalletSnapshot(from: refreshResult,
                  walletStore: walletStore, preferences: preferences) else { return }
        let currentUTXOs = completedSnapshot.utxos
        let currentOutpoints = Set(currentUTXOs.map(\.id))
        let removedOutpoints = previousOutpoints.subtracting(currentOutpoints)
        let addedUTXOs = currentUTXOs.filter {
            !previousOutpoints.contains($0.id)
        }
        syncService.saveTargetedReconciliation(ids: addedUTXOs.map(\.txID), outpoints: removedOutpoints,
            profile: profile, walletStore: walletStore)
        if removedOutpoints.isEmpty {
            walletStore.recordObservedUTXOTransactions(
                profileID: profile.id,
                addedUTXOs: addedUTXOs
            )
        }
        if !addedUTXOs.isEmpty || !removedOutpoints.isEmpty {
            syncService.requestIncrementalHistoryRefresh(profile: profile, walletStore: walletStore)
        }
        scheduleNotificationFollowUp(context: context,
            spentUTXOs: previousUTXOs.filter { removedOutpoints.contains($0.id) })
        syncService.resumeTargetedReconciliation(profile: profile, walletStore: walletStore)
    }

    @MainActor
    private func refreshVaults(profile: WalletProfile, context: WalletSyncService.RefreshContext) async {
        guard isRefreshCurrent(context) else { return }
        await protectedVaultStore.refreshProgrammableUTXOs(
            profile: profile, engine: engine, preferences: preferences,
            isCurrent: { isRefreshCurrent(context) })
    }

    private func scheduleNotificationFollowUp(context: WalletSyncService.RefreshContext, spentUTXOs: [WalletUTXO]) {
        let spent = Dictionary(spentUTXOs.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        notificationFollowUp.enqueue(key: context, work: spent,
            merge: { pending, added in pending.merge(added, uniquingKeysWith: { _, latest in latest }) }) { spent in
            guard isRefreshCurrent(context), let profile = walletStore.selectedProfile else { return }
            // The balance handler already saved every added ID and removed
            // outpoint. This work only enriches hints and repairs history.
            if !spent.isEmpty {
                let addresses = (try? await engine.addressesOwningUTXOs(Array(spent.values), profile: profile)) ?? []
                guard isRefreshCurrent(context) else { return }
                await syncService.reconcileRecentOutgoingTransactions(
                    removedOutpointIDs: Set(spent.keys), addresses: addresses,
                    profile: profile, walletStore: walletStore)
            }
            guard isRefreshCurrent(context) else { return }
            await syncService.reconcileRecentOutgoingTransactions(addresses: [], profile: profile, walletStore: walletStore)
            guard isRefreshCurrent(context) else { return }
            async let vaultRefresh: Void = refreshVaults(profile: profile, context: context)
            await syncService.reconcilePendingTransactions(profile: profile, walletStore: walletStore)
            guard isRefreshCurrent(context) else { return }
            await syncService.reconcileTransactionsObservedByOtherWallets(profile: profile, walletStore: walletStore)
            guard isRefreshCurrent(context) else { return }
            await refreshConfirmationScoreIfNeeded()
            guard isRefreshCurrent(context) else { return }
            walletStore.reloadCachedTransactions(profileID: profile.id)
            await vaultRefresh
        }
    }

    private func periodicallyResolveConfirmations() async {
        guard scenePhase == .active, let profileID = walletStore.selectedProfileID else { return }
        while !Task.isCancelled {
            guard scenePhase == .active, walletStore.selectedProfileID == profileID,
                  let profile = walletStore.selectedProfile else { return }
            if syncService.isNetworkAvailable && !profile.requiresInitialDiscovery && !profile.requiresInitialHistorySync {
                syncService.resumeTargetedReconciliation(profile: profile, walletStore: walletStore)
                syncService.scheduleCoinbaseClassification(profile: profile, walletStore: walletStore)
                await syncService.reconcilePendingTransactions(profile: profile, walletStore: walletStore)
                guard !Task.isCancelled, walletStore.selectedProfileID == profileID else { return }
                await refreshConfirmationScoreIfNeeded()
            }
            let delay = syncService.confirmationMaintenanceDelay(profile: profile, walletStore: walletStore)
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
        }
    }
}

private struct WalletTabContextMenu: UIViewControllerRepresentable {
    let tabOrder: [AppTab]
    let profiles: [WalletProfile]
    let selectedProfileID: UUID?
    let selectedNetwork: KaspaNetwork
    let onSelect: (WalletProfile) -> Void
    let onSelectNetwork: (KaspaNetwork) -> Void
    let onAddWallet: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            tabOrder: tabOrder,
            profiles: profiles,
            selectedProfileID: selectedProfileID,
            selectedNetwork: selectedNetwork,
            onSelect: onSelect,
            onSelectNetwork: onSelectNetwork,
            onAddWallet: onAddWallet
        )
    }

    func makeUIViewController(context: Context) -> InstallerViewController {
        let controller = InstallerViewController()
        controller.onTabBarAvailable = { tabBar in
            context.coordinator.installIfNeeded(on: tabBar)
        }
        return controller
    }

    func updateUIViewController(
        _ uiViewController: InstallerViewController,
        context: Context
    ) {
        context.coordinator.tabOrder = tabOrder
        context.coordinator.profiles = profiles
        context.coordinator.selectedProfileID = selectedProfileID
        context.coordinator.selectedNetwork = selectedNetwork
        context.coordinator.onSelect = onSelect
        context.coordinator.onSelectNetwork = onSelectNetwork
        context.coordinator.onAddWallet = onAddWallet
        uiViewController.refreshInstallation()
    }

    static func dismantleUIViewController(_ uiViewController: InstallerViewController, coordinator: Coordinator) {
        uiViewController.onTabBarAvailable = nil
        coordinator.removeInteractions()
    }

    final class InstallerViewController: UIViewController {
        var onTabBarAvailable: ((UITabBar) -> Void)?

        private final class WindowObserverView: UIView {
            var onWindowChanged: (() -> Void)?
            override func didMoveToWindow() {
                super.didMoveToWindow()
                onWindowChanged?()
            }
        }

        override func loadView() {
            let observer = WindowObserverView()
            observer.backgroundColor = .clear
            observer.isUserInteractionEnabled = false
            observer.onWindowChanged = { [weak self] in self?.refreshInstallation() }
            view = observer
        }

        func refreshInstallation() {
            findTabBar()
            // SwiftUI may replace/reorder UIKit tab controls after this update.
            DispatchQueue.main.async { [weak self] in self?.findTabBar() }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            refreshInstallation()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            findTabBar()
        }

        func findTabBar() {
            guard let rootView = view.window?.rootViewController?.view,
                  let tabBar = findTabBar(in: rootView) else { return }
            onTabBarAvailable?(tabBar)
        }

        private func findTabBar(in view: UIView) -> UITabBar? {
            guard !view.isHidden, view.alpha > 0 else { return nil }
            if let tabBar = view as? UITabBar, tabBar.items?.isEmpty == false {
                return tabBar
            }

            for subview in view.subviews {
                if let tabBar = findTabBar(in: subview) {
                    return tabBar
                }
            }

            return nil
        }
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var tabOrder: [AppTab]
        var profiles: [WalletProfile]
        var selectedProfileID: UUID?
        var selectedNetwork: KaspaNetwork
        var onSelect: (WalletProfile) -> Void
        var onSelectNetwork: (KaspaNetwork) -> Void
        var onAddWallet: () -> Void

        private weak var installedTabBar: UITabBar?
        private var installedInteractions: [UIContextMenuInteraction] = []

        init(
            tabOrder: [AppTab],
            profiles: [WalletProfile],
            selectedProfileID: UUID?,
            selectedNetwork: KaspaNetwork,
            onSelect: @escaping (WalletProfile) -> Void,
            onSelectNetwork: @escaping (KaspaNetwork) -> Void,
            onAddWallet: @escaping () -> Void
        ) {
            self.tabOrder = tabOrder
            self.profiles = profiles
            self.selectedProfileID = selectedProfileID
            self.selectedNetwork = selectedNetwork
            self.onSelect = onSelect
            self.onSelectNetwork = onSelectNetwork
            self.onAddWallet = onAddWallet
        }

        func removeInteractions() {
            for interaction in installedInteractions { interaction.view?.removeInteraction(interaction) }
            installedInteractions.removeAll()
            installedTabBar = nil
        }

        private func itemControls(in view: UIView) -> [UIControl] {
            guard !view.isHidden, view.alpha > 0 else { return [] }
            let nested = view.subviews.flatMap { itemControls(in: $0) }
            if !nested.isEmpty { return nested }
            guard let control = view as? UIControl,
                  control.bounds.width > 0, control.bounds.height > 0 else { return [] }
            return [control]
        }

        func installIfNeeded(on tabBar: UITabBar) {
            if installedTabBar !== tabBar { removeInteractions(); installedTabBar = tabBar }
            let controls = itemControls(in: tabBar)
            installedInteractions.removeAll { interaction in
                guard let view = interaction.view, controls.contains(where: { $0 === view }) else {
                    interaction.view?.removeInteraction(interaction)
                    return true
                }
                return false
            }
            for control in controls {
                guard !installedInteractions.contains(where: { $0.view === control }) else { continue }
                let interaction = UIContextMenuInteraction(delegate: self)
                control.addInteraction(interaction)
                installedInteractions.append(interaction)
            }
        }

        private func labelTitles(in view: UIView) -> [String] {
            let own = (view as? UILabel)?.text.map { [$0] } ?? []
            return own + view.subviews.flatMap { labelTitles(in: $0) }
        }

        private func tab(for control: UIControl) -> AppTab? {
            guard let tabBar = installedTabBar, control.isDescendant(of: tabBar),
                  !control.isHidden, control.alpha > 0 else { return nil }
            // Visible titles work even when UIKit leaves the control's accessibility
            // label unset or augments it. Resolve identity again when the menu opens.
            let labels = labelTitles(in: control) + [control.accessibilityLabel].compactMap { $0 }
            let identified = Set(AppTab.allCases.filter { labels.contains($0.title) })
            if identified.count == 1 { return identified.first }

            // Read the live UITabBarItem order, not a cached index or preference
            // order that may be ahead of UIKit while a reorder is being applied.
            let controls = itemControls(in: tabBar).sorted {
                let lhs = $0.convert($0.bounds, to: tabBar).midX
                let rhs = $1.convert($1.bounds, to: tabBar).midX
                return tabBar.effectiveUserInterfaceLayoutDirection == .rightToLeft ? lhs > rhs : lhs < rhs
            }
            guard let items = tabBar.items, items.count == controls.count,
                  let index = controls.firstIndex(where: { $0 === control }),
                  let title = items[index].title else { return nil }
            return AppTab.allCases.first { $0.title == title }
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard let control = interaction.view as? UIControl,
                  let selected = tab(for: control), selected == .wallet || selected == .settings else { return nil }
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) {
                [weak self, weak control] _ in
                guard let self, let control, self.tab(for: control) == selected else { return nil }
                return selected == .settings ? self.networkMenu() : self.walletMenu()
            }
        }

        private func networkMenu() -> UIMenu {
            let networkActions = KaspaNetwork.allCases.map { network in
                UIAction(
                    title: network.title,
                    state: network == selectedNetwork ? .on : .off
                ) { [weak self] _ in
                    self?.onSelectNetwork(network)
                }
            }
            return UIMenu(children: networkActions)
        }

        private func walletMenu() -> UIMenu {
            let walletActions = profiles.map { profile in
                UIAction(
                    title: profile.name,
                    image: UIImage(systemName: "wallet.pass"),
                    state: profile.id == selectedProfileID ? .on : .off
                ) { [weak self] _ in
                    self?.onSelect(profile)
                }
            }

            let addAction = UIAction(
                title: "New Account",
                image: UIImage(systemName: "plus")
            ) { [weak self] _ in
                self?.onAddWallet()
            }

            let accounts = UIMenu(options: .displayInline, children: walletActions)
            let addAccount = UIMenu(options: .displayInline, children: [addAction])
            return UIMenu(children: [accounts, addAccount])
        }
    }
}

struct UTXOsView: View {
    private enum SortOrder: String, CaseIterable, Identifiable {
        case newest, amountHighest, amountLowest

        var id: String { rawValue }
        var title: String {
            switch self {
            case .newest: "Newest"
            case .amountHighest: "Amount: Highest First"
            case .amountLowest: "Amount: Lowest First"
            }
        }
    }

    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all, kyc, nonKYC, unassigned

        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "All"
            case .kyc: "KYC"
            case .nonKYC: "Non-KYC"
            case .unassigned: "Unassigned"
            }
        }
    }

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var priceService: PriceService
    @Environment(\.openURL) private var openURL

    @State private var portfolioQuickAdd: UTXOPortfolioQuickAddRequest?
    @State private var editingLabelUTXOID: String?
    @State private var draftLabel = ""
    @State private var isLabelEditorPresented = false
    @State private var knownUTXOIDs: Set<String> = []
    @State private var newlyArrivedUTXOIDs: Set<String> = []
    @AppStorage("kassigner.utxoDisplaySortByWallet.v1") private var savedSortOrdersJSON = "{}"
    @AppStorage("kassigner.utxoDisplayStatusByWallet.v1") private var savedStatusFiltersJSON = "{}"

    @FocusState private var labelEditorFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if walletStore.selectedProfile == nil {
                    ContentUnavailableView(
                        "No UTXOs",
                        systemImage: "square.stack.3d.up"
                    )
                } else if syncService.snapshot == nil {
                    ContentUnavailableView(
                        "No UTXO Data",
                        systemImage: "square.stack.3d.up.slash",
                        description: Text("Refresh the wallet to load its current UTXOs.")
                    )
                } else if utxos.isEmpty {
                    ContentUnavailableView(
                        "No UTXOs",
                        systemImage: "square.stack.3d.up"
                    )
                } else {
                    VStack(spacing: 0) {
                        ScrollView {
                            if displayedUTXOs.isEmpty {
                                ContentUnavailableView(
                                    "No Matching UTXOs",
                                    systemImage: "line.3.horizontal.decrease",
                                    description: Text("No UTXOs match the selected status.")
                                )
                            } else {
                                LazyVStack(spacing: 10) {
                                    ForEach(displayedUTXOs) { utxo in
                                        utxoCard(utxo, isNew: newlyArrivedUTXOIDs.contains(utxo.id))
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.bottom, 20)
                            }
                        }
                        .refreshable {
                            await refreshUTXOs()
                        }
                        .scrollDismissesKeyboard(.interactively)
                    }
                    .background(Color(.systemGroupedBackground))
                }
            }
            .navigationTitle("UTXOs")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section("Sort") {
                            Picker("Sort UTXOs", selection: Binding(get: { sortOrder }, set: saveSortOrder)) {
                                ForEach(SortOrder.allCases) { order in
                                    Text(order.title).tag(order)
                                }
                            }
                        }
                        Section("Status") {
                            Picker("Filter by Status", selection: Binding(get: { statusFilter }, set: saveStatusFilter)) {
                                ForEach(StatusFilter.allCases) { filter in
                                    Text(filter.title).tag(filter)
                                }
                            }
                        }
                        Section {
                            Menu("Mark All") {
                                ForEach([StatusFilter.kyc, .nonKYC, .unassigned]) { status in
                                    Button {
                                        markAll(status)
                                    } label: {
                                        HStack {
                                            Text(status.title)
                                            if bulkMarkStatus == status {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                            .disabled(!canMarkAll)
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                    }
                    .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                    .accessibilityLabel("Filter and Sort UTXOs")
                    .accessibilityValue("\(sortOrder.title), \(statusFilter.title)")
                    .disabled(walletStore.selectedProfile == nil)
                }
            }
            .onAppear {
                coinControlStore.activate(profile: walletStore.selectedProfile)
                knownUTXOIDs = Set(utxos.map(\.id))
            }
            .onChange(of: utxos.map(\.id)) { _, ids in
                let current = Set(ids)

                if !knownUTXOIDs.isEmpty {
                    newlyArrivedUTXOIDs = current.subtracting(knownUTXOIDs)
                }

                knownUTXOIDs = current
            }
            .onChange(of: walletStore.selectedProfileID) { _, newValue in
                dismissLabelEditor()
                portfolioQuickAdd = nil
                coinControlStore.activate(profile: walletStore.selectedProfile)
            }
            .sheet(item: $portfolioQuickAdd) { request in
                UTXOPortfolioQuickAddView(request: request)
            }
            .overlay {
                if isLabelEditorPresented,
                   let utxoID = editingLabelUTXOID,
                   let utxo = utxos.first(where: { $0.id == utxoID }) {
                    labelEditorOverlay(for: utxo)
                }
            }
        }
    }

    private var canMarkAll: Bool {
        guard let profile = walletStore.selectedProfile else { return false }
        return syncService.snapshotProfileID == profile.id
            && profile.network == preferences.network.rawValue && !utxos.isEmpty
    }

    private var bulkMarkStatus: StatusFilter? {
        let outputs = utxos
        guard let first = outputs.first else { return nil }
        let status = coinControlStore.kycStatus(for: first)
        guard outputs.dropFirst().allSatisfy({ coinControlStore.kycStatus(for: $0) == status }) else { return nil }
        switch status {
        case .kyc: return .kyc
        case .nonKYC: return .nonKYC
        case nil: return .unassigned
        }
    }

    private func markAll(_ choice: StatusFilter?) {
        guard canMarkAll, let profile = walletStore.selectedProfile, let choice else { return }
        let status: UTXOKYCStatus?
        switch choice {
        case .kyc: status = .kyc
        case .nonKYC: status = .nonKYC
        case .unassigned: status = nil
        case .all: return
        }
        coinControlStore.setKYCStatus(status, for: utxos, profile: profile)
    }

    private func refreshUTXOs() async {
        guard let profile = walletStore.selectedProfile else { return }
        _ = await syncService.refreshBalance(profile: profile, walletStore: walletStore,
            engine: engine, preferences: preferences)
    }

    private var utxos: [WalletUTXO] {
        (syncService.snapshot?.utxos ?? []).sorted {
            if $0.blockDAAScore != $1.blockDAAScore {
                return $0.blockDAAScore > $1.blockDAAScore
            }

            if $0.txID != $1.txID {
                return $0.txID < $1.txID
            }

            return $0.index < $1.index
        }
    }

    private var savedSortOrders: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(savedSortOrdersJSON.utf8))) ?? [:]
    }

    private var sortOrder: SortOrder {
        guard let profile = walletStore.selectedProfile,
              let value = savedSortOrders[profile.stableIdentity],
              let order = SortOrder(rawValue: value) else { return .newest }
        return order
    }

    private func saveSortOrder(_ order: SortOrder) {
        guard let profile = walletStore.selectedProfile else { return }
        var choices = savedSortOrders
        choices[profile.stableIdentity] = order.rawValue
        guard let data = try? JSONEncoder().encode(choices),
              let json = String(data: data, encoding: .utf8) else { return }
        savedSortOrdersJSON = json
    }

    private var displayedUTXOs: [WalletUTXO] {
        let order = sortOrder
        let filter = statusFilter
        let matching = utxos.filter {
            let status = coinControlStore.kycStatus(for: $0)
            switch filter {
            case .all: return true
            case .kyc: return status == .kyc
            case .nonKYC: return status == .nonKYC
            case .unassigned: return status == nil
            }
        }
        guard order != .newest else { return matching }
        // Preserve the existing newest order for equal amounts. The original
        // `utxos` array remains the source for change detection and card logic.
        return matching.enumerated().sorted {
            if $0.element.amount != $1.element.amount {
                return order == .amountHighest
                    ? $0.element.amount > $1.element.amount
                    : $0.element.amount < $1.element.amount
            }
            return $0.offset < $1.offset
        }.map { $0.element }
    }

    private var savedStatusFilters: [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(savedStatusFiltersJSON.utf8))) ?? [:]
    }

    private var statusFilter: StatusFilter {
        guard let profile = walletStore.selectedProfile,
              let value = savedStatusFilters[profile.stableIdentity],
              let filter = StatusFilter(rawValue: value) else { return .all }
        return filter
    }

    private func saveStatusFilter(_ filter: StatusFilter) {
        guard let profile = walletStore.selectedProfile else { return }
        var choices = savedStatusFilters
        choices[profile.stableIdentity] = filter.rawValue
        guard let data = try? JSONEncoder().encode(choices),
              let json = String(data: data, encoding: .utf8) else { return }
        savedStatusFiltersJSON = json
    }

    private func utxoCard(_ utxo: WalletUTXO, isNew: Bool) -> some View {
        let label = coinControlStore.label(for: utxo)
        let kycStatus = coinControlStore.kycStatus(for: utxo)

        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 9) {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(formatKas(utxo.amount))
                                .font(.body.weight(.regular).monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .allowsTightening(true)
                                .foregroundStyle(.primary)

                            if let usdValue = usdValueText(for: utxo) {
                                Text(usdValue)
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 3) {
                            HStack(spacing: 8) {
                                Button {
                                    guard let profile = walletStore.selectedProfile else { return }
                                    portfolioQuickAdd = UTXOPortfolioQuickAddRequest(
                                        utxo: utxo, profile: profile,
                                        notes: coinControlStore.label(for: utxo),
                                        date: walletStore.transactions.first {
                                            $0.profileID == profile.id && $0.transactionID.lowercased() == utxo.txID.lowercased()
                                        }?.broadcastAt
                                    )
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.body.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .scaleEffect(0.9)
                                        .frame(minWidth: 32, minHeight: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(SubtlePressButtonStyle())
                                .accessibilityLabel("Add UTXO to portfolio")
                                kycStatusMenu(for: utxo, status: kycStatus)
                            }

                            Text(utxoTypeLabel(for: utxo))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .padding(.top, 3)
                        }
                    }

                    Divider()
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Transaction ID")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()

                }

                Button {
                    openURL(preferences.explorer.transactionURL(utxo.txID, network: preferences.network))
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Text(utxo.txID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                }
                .buttonStyle(SubtlePressButtonStyle())
            }

            if let address = AddressDetailsData.address(for: utxo.scriptPublicKey, network: preferences.network) {
                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    Text("Output Address")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Button {
                        openURL(preferences.explorer.addressURL(address, network: preferences.network))
                    } label: {
                        HStack(alignment: .top, spacing: 8) {
                            Text(address)
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        }
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .accessibilityLabel(Text("Open address \(address) in explorer"))
                }
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Text("Label")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .leading)

                Button {
                    beginEditingLabel(for: utxo)
                } label: {
                    HStack(spacing: 8) {
                        if label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Color.clear
                                .frame(height: 18)
                        } else {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(3)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SubtlePressButtonStyle())
                .accessibilityLabel(label.isEmpty ? "Add label" : "Edit label")
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(
                    Color.primary.opacity(0.05),
                    lineWidth: 1
                )
        }
    }

    private func kycStatusMenu(
        for utxo: WalletUTXO,
        status: UTXOKYCStatus?
    ) -> some View {
        Menu {
            Button {
                coinControlStore.setKYCStatus(.kyc, for: utxo)
            } label: {
                Label("KYC", systemImage: "exclamationmark.shield")
            }

            Button {
                coinControlStore.setKYCStatus(.nonKYC, for: utxo)
            } label: {
                Label("Non-KYC", systemImage: "checkmark.shield")
            }

            if status != nil {
                Divider()
                Button(role: .destructive) {
                    coinControlStore.setKYCStatus(nil, for: utxo)
                } label: {
                    Label("Clear Status", systemImage: "xmark.circle")
                }
            }
        } label: {
            UTXOKYCStatusBadge(status: status)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            status.map { "KYC status: \($0.title)" } ?? "Set KYC status"
        )
        .accessibilityHint("Choose whether this UTXO is KYC or Non-KYC.")
    }

    private func utxoTypeLabel(for utxo: WalletUTXO) -> String {
        switch utxo.derivationChain?.lowercased() {
        case "receive": "Receive"
        case "change": "Change"
        default: "Unknown"
        }
    }

    private func beginEditingLabel(for utxo: WalletUTXO) {
        draftLabel = coinControlStore.label(for: utxo)
        editingLabelUTXOID = utxo.id
        isLabelEditorPresented = true

        Task { @MainActor in
            await Task.yield()
            labelEditorFocused = true
        }
    }

    private func dismissLabelEditor() {
        labelEditorFocused = false
        isLabelEditorPresented = false
        editingLabelUTXOID = nil
        draftLabel = ""
    }

    private func saveLabel(for utxo: WalletUTXO) {
        coinControlStore.setLabel(
            draftLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            for: utxo
        )
        dismissLabelEditor()
    }

    private func labelEditorOverlay(for utxo: WalletUTXO) -> some View {
        ZStack {
            Color.black.opacity(0.30)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                Text(coinControlStore.label(for: utxo).isEmpty ? "Add Label" : "Edit Label")
                    .font(.headline)

                TextField("", text: $draftLabel, axis: .vertical)
                    .focused($labelEditorFocused)
                    .font(.body)
                    .lineLimit(1...5)
                    .textInputAutocapitalization(.sentences)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        Color(.tertiarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )

                HStack(spacing: 12) {
                    Button("Cancel") {
                        dismissLabelEditor()
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)

                    Button("Save") {
                        saveLabel(for: utxo)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            .frame(maxWidth: 350)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
            .padding(.horizontal, 24)
            .offset(y: -50)
        }
        .ignoresSafeArea(.keyboard)
        .zIndex(100)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 14)
            Text(value)
                .multilineTextAlignment(.trailing)
        }
    }

    private func formatKas(_ amount: UInt64) -> String {
        KasAmountFormat.transaction(amount)
            + "\u{00A0}" + preferences.network.currencySymbol
    }

    private func usdValueText(for utxo: WalletUTXO) -> String? {
        guard let price = priceService.price(for: .usd),
              price.isFinite,
              price > 0 else { return nil }

        return (utxo.amountKas * price).formatted(
            .currency(code: "USD")
                .precision(.fractionLength(2))
        )
    }

    private func shortTransactionID(_ transactionID: String) -> String {
        guard transactionID.count > 18 else { return transactionID }
        return "\(transactionID.prefix(14))…\(transactionID.suffix(10))"
    }

    private var accentColor: Color {
        Color(red: 0.20, green: 0.62, blue: 0.57)
    }

}
