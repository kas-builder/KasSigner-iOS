import SwiftUI
import SwiftData
import UIKit

@main
struct KasSignerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var walletStore = WalletStore()
    @StateObject private var engine = KasSignerEngine()
    @StateObject private var preferences = AppPreferences()
    @StateObject private var syncService = WalletSyncService()
    @StateObject private var liveRPCService = KaspaLiveRPCService()
    @StateObject private var coinControlStore = UTXOCoinControlStore()
    @StateObject private var priceService = PriceService.shared
    @StateObject private var appLockService = AppLockService()
    @StateObject private var copyFeedbackCenter = CopyFeedbackCenter()
    @StateObject private var protectedVaultStore = ProtectedVaultStore()
    @StateObject private var notificationSettings = NotificationSettings()
    @StateObject private var notificationBackend = NotificationBackendClient()

    var body: some Scene {
        WindowGroup {
            ZStack {
                AppSecurityContainer {
                    RootView()
                }

                if priceService.isPreparingInitialHistory {
                    HistoricalPricePreparationView(
                        startedAt: priceService.historicalPreparationStartedAt ?? Date()
                    )
                    .transition(.opacity)
                    .zIndex(3)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: priceService.isPreparingInitialHistory)
            .preferredColorScheme(preferredColorScheme)
            .environmentObject(walletStore)
            .environmentObject(engine)
            .environmentObject(preferences)
            .environmentObject(syncService)
            .environmentObject(liveRPCService)
            .environmentObject(coinControlStore)
            .environmentObject(priceService)
            .environmentObject(appLockService)
            .environmentObject(copyFeedbackCenter)
            .environmentObject(protectedVaultStore)
            .environmentObject(notificationSettings)
            .environmentObject(notificationBackend)
            .task(id: notificationSettings.configuration) {
                guard notificationSettings.storageError == nil, notificationBackend.isPaired else { return }
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                await notificationBackend.perform("sync", settings: notificationSettings)
            }
            .task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard scenePhase == .active, notificationSettings.storageError == nil,
                          notificationBackend.isPaired, !notificationBackend.busy,
                          notificationBackend.synchronizedConfiguration != notificationSettings.configuration else { continue }
                    await notificationBackend.perform("sync", settings: notificationSettings)
                }
            }
            .modelContainer(for: [PortfolioAccount.self, PortfolioTransaction.self])
            .alert("Wallet Settings", isPresented: Binding(
                get: { preferences.persistenceAlert != nil },
                set: { if !$0 { preferences.persistenceAlert = nil } }
            )) {
                Button("OK", role: .cancel) { preferences.persistenceAlert = nil }
            } message: {
                Text(preferences.persistenceAlert ?? "")
            }
            .task {
                coinControlStore.migrateExistingWallets(walletStore.profiles)
                _ = walletStore.resumePendingAccountDeletions { profileID in
                    WalletSnapshotCache.shared.remove(profileID: profileID)
                    coinControlStore.removeProfileSession(profileID: profileID)
                }
                for profile in walletStore.profiles {
                    _ = protectedVaultStore.registerWallet(profile)
                }
                await priceService.prepareHistoricalPrices()
                await priceService.refreshHistoricalPricesIfNeeded()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                notificationSettings.reload()
                if notificationBackend.isPaired {
                    Task { await notificationBackend.perform("sync", settings: notificationSettings) }
                }
                _ = walletStore.resumePendingAccountDeletions { profileID in
                    WalletSnapshotCache.shared.remove(profileID: profileID)
                    coinControlStore.removeProfileSession(profileID: profileID)
                }
            }
            .onChange(of: walletStore.profiles) { _, profiles in
                preferences.migrateExistingWallets(profiles)
                preferences.activate(walletStore.selectedProfile)
                for profile in profiles {
                    _ = protectedVaultStore.registerWallet(profile)
                }
            }
        }
    }

    private var preferredColorScheme: ColorScheme? {
        switch preferences.appearanceTheme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

private struct HistoricalPricePreparationView: View {
    let startedAt: Date
    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { timeline in
            let fraction = min(1, max(0, timeline.date.timeIntervalSince(startedAt) / 5))
            ZStack {
                Color(uiColor: .systemBackground).ignoresSafeArea()
                VStack(spacing: 18) {
                    Text("Preparing Price History")
                        .font(.headline)
                    ProgressView(value: fraction)
                        .progressViewStyle(.linear)
                        .tint(teal)
                        .frame(maxWidth: 240)
                    Text("Building the local portfolio chart cache")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(28)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preparing local portfolio price history")
            .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
        }
    }
}

private struct AppSecurityContainer<Content: View>: View {
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var syncService: WalletSyncService
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("kassigner.security.decoyLaunchScreenEnabled")
    private var decoyLaunchScreenEnabled = false
    @State private var deferPrivacyCoverUntilBackground = false
    @State private var didAttemptAutomaticUnlock = false

    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        // Keep the same content position while protected so tabs and navigation
        // stacks survive authentication and brief background interruptions.
        content
            .allowsHitTesting(!isProtected)
            .accessibilityHidden(isProtected)
            .opacity(isProtected ? 0 : 1)
            .background {
                AppSecurityWindow(isPresented: isProtected, shield: securityShield
                    .environmentObject(appLockService)
                    .preferredColorScheme(coverColorScheme))
                    .frame(width: 0, height: 0)
            }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                syncService.persistObservedVirtualBlueScore()
                deferPrivacyCoverUntilBackground = false
                didAttemptAutomaticUnlock = false
                appLockService.sceneDidEnterBackground()
            case .active:
                appLockService.sceneDidBecomeActive()
                Task { await automaticallyUnlockIfNeeded() }
            default:
                break
            }
        }
        .task {
            await automaticallyUnlockIfNeeded()
        }
        .onChange(of: appLockService.isAuthenticating) { _, authenticating in
            if !authenticating {
                // A backgrounded authentication may finish after reactivation.
                // Start the new session's prompt without reopening protected content.
                Task { await automaticallyUnlockIfNeeded() }
            }
        }
        .onChange(of: decoyLaunchScreenEnabled) { _, _ in
            // Enabling the cover from Security settings must not hide those
            // settings before the user finishes choosing the unlock gesture.
            // The cover takes effect after the app backgrounds or relaunches.
            deferPrivacyCoverUntilBackground = true
        }
    }

    private func automaticallyUnlockIfNeeded() async {
        guard scenePhase == .active, appLockService.isLocked,
              !showsWeatherCover, !didAttemptAutomaticUnlock,
              !appLockService.isAuthenticating else { return }
        didAttemptAutomaticUnlock = true
        await appLockService.unlock()
    }

    private var showsWeatherCover: Bool {
        appLockService.shouldPresentPrivacyCover(enabled: decoyLaunchScreenEnabled,
            deferredUntilBackground: deferPrivacyCoverUntilBackground)
    }

    private var isProtected: Bool { showsWeatherCover || shouldCoverContent }

    private var coverColorScheme: ColorScheme? {
        switch preferences.appearanceTheme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    @ViewBuilder private var securityShield: some View {
        if showsWeatherCover {
            WeatherCoverView {
                _ = await appLockService.unlockFromPrivacyCover()
            }
        } else {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
                .overlay {
                    if scenePhase == .active, appLockService.isLocked,
                       didAttemptAutomaticUnlock, !appLockService.isAuthenticating {
                        unlockRetryButton
                    }
                }
                .transaction { $0.animation = nil }
        }
    }

    private var shouldCoverContent: Bool {
        AppLockService.shouldCoverContent(
            needsAuthentication: appLockService.requiresForegroundAuthentication,
            hidePreview: preferences.hideAppSwitcherPreview, phase: scenePhase)
    }

    private var unlockRetryButton: some View {
        Button {
            Task { await appLockService.unlock() }
        } label: {
            Text("Unlock KasSigner-iOS")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(appLockService.isAuthenticating)
        .frame(maxWidth: 280)
        .padding()
    }
}

/// A scene-local window also covers sheets presented above the main hosting view.
/// The underlying app stays mounted; authentication never recreates its navigation.
private struct AppSecurityWindow<Shield: View>: UIViewRepresentable {
    let isPresented: Bool
    let shield: Shield

    func makeCoordinator() -> Coordinator { Coordinator(shield: shield) }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.onWindowChanged = { [weak coordinator = context.coordinator, weak view] in
            coordinator?.refresh(source: view?.window)
        }
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        context.coordinator.shield = shield
        context.coordinator.isPresented = isPresented
        context.coordinator.refresh(source: view.window)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: Coordinator) {
        view.onWindowChanged = nil
        coordinator.hide()
    }

    final class AnchorView: UIView {
        var onWindowChanged: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChanged?()
        }
    }

    @MainActor final class Coordinator {
        var shield: Shield
        var isPresented = false
        private var window: UIWindow?
        private var host: UIHostingController<Shield>?
        private weak var previousKeyWindow: UIWindow?

        init(shield: Shield) { self.shield = shield }

        func refresh(source: UIWindow?) {
            guard isPresented else { hide(); return }
            guard let source, let scene = source.windowScene else { return }
            if window?.windowScene !== scene {
                hide()
                let host = UIHostingController(rootView: shield)
                host.view.backgroundColor = .systemBackground
                host.view.accessibilityViewIsModal = true
                let window = UIWindow(windowScene: scene)
                window.windowLevel = .alert + 1
                window.backgroundColor = .systemBackground
                window.rootViewController = host
                self.host = host
                self.window = window
            }
            host?.rootView = shield
            if let window, window.isHidden {
                previousKeyWindow = scene.windows.first(where: \.isKeyWindow) ?? source
                source.endEditing(true)
                window.makeKeyAndVisible()
                UIAccessibility.post(notification: .screenChanged, argument: nil)
            }
        }

        func hide() {
            guard let window else { return }
            let restoreKeyWindow = window.isKeyWindow
            window.isHidden = true
            window.rootViewController = nil
            self.window = nil
            host = nil
            if restoreKeyWindow { previousKeyWindow?.makeKey() }
            previousKeyWindow = nil
        }
    }
}
