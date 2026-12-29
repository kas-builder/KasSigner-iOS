import SwiftUI
import UIKit
import CryptoKit

private extension Notification.Name {
    static let protectedVaultFundingCompleted = Notification.Name(
        "org.kassigner.protectedVaultFundingCompleted"
    )
}

private func vaultSummaryHeader(isArchived: Bool) -> some View {
    HStack(spacing: 5) {
        Text("Summary")
            .foregroundStyle(.secondary)
        if isArchived {
            Text("(Archived)")
                .foregroundStyle(.red)
                .fontWeight(.semibold)
        }
    }
}

struct SetupDraftAddressValidationRequest: Equatable {
    let address: String
    let network: String

    init(address: String, network: String) {
        self.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "kaspatest://", with: "kaspatest:", options: [.caseInsensitive])
            .replacingOccurrences(of: "kaspa://", with: "kaspa:", options: [.caseInsensitive])
        self.network = network
    }
}

struct SetupDraftAddressValidationState {
    private(set) var result: AddressValidationResult?
    private(set) var isValidating = false
    private var token: UUID?

    mutating func begin() -> UUID {
        let token = UUID()
        self.token = token
        result = nil
        isValidating = true
        return token
    }

    @discardableResult
    mutating func complete(_ result: AddressValidationResult, token: UUID) -> Bool {
        guard self.token == token else { return false }
        self.result = result
        self.token = nil
        isValidating = false
        return true
    }

    mutating func cancel(token: UUID) {
        guard self.token == token else { return }
        self.token = nil
        isValidating = false
    }
}

@MainActor
private func revalidateSetupDraftAddress(
    address: Binding<String>, state: Binding<SetupDraftAddressValidationState>,
    network: String, engine: KasSignerEngine
) async {
    let request = SetupDraftAddressValidationRequest(address: address.wrappedValue, network: network)
    guard !request.address.isEmpty else {
        state.wrappedValue = SetupDraftAddressValidationState()
        return
    }
    let token = state.wrappedValue.begin()
    defer { state.wrappedValue.cancel(token: token) }
    do {
        try await Task.sleep(for: .milliseconds(250))
        let result = try await engine.validateAddress(request.address)
        try Task.checkCancellation()
        guard request == SetupDraftAddressValidationRequest(address: address.wrappedValue, network: network) else { return }
        if state.wrappedValue.complete(result, token: token), result.valid, result.network == network,
           let normalized = result.normalized, normalized != address.wrappedValue {
            address.wrappedValue = normalized
        }
    } catch is CancellationError {
        // Cancellation leaves the field unchecked; the next appearance restarts it.
    } catch {
        guard !Task.isCancelled,
              request == SetupDraftAddressValidationRequest(address: address.wrappedValue, network: network) else { return }
        state.wrappedValue.complete(AddressValidationResult(
            valid: false, network: nil, normalized: nil, reason: error.localizedDescription), token: token)
    }
}

private struct SetupDraftAddressRevalidation: ViewModifier {
    @Binding var address: String
    @Binding var state: SetupDraftAddressValidationState
    let network: String
    @EnvironmentObject private var engine: KasSignerEngine

    func body(content: Content) -> some View {
        content.task(id: SetupDraftAddressValidationRequest(address: address, network: network)) {
            await revalidateSetupDraftAddress(address: $address, state: $state, network: network, engine: engine)
        }
    }
}

private struct ProtectedVaultAddressDraft: Identifiable {
    let id = UUID()
    var address = ""
    var validationState = SetupDraftAddressValidationState()
    var validation: AddressValidationResult? { validationState.result }
    var isValidating: Bool { validationState.isValidating }

    init(address: String = "") {
        self.address = address
    }
}

private struct ProtectedVaultAddressDisplayCard: View {
    let title: String
    let address: String

    var body: some View {
        SendReviewAddressCard(
            title: title, address: address,
            accessibilityLabel: "Copy \(title)"
        )
    }
}

private struct ProtectedVaultInfoCard: View {
    let message: String
    let symbol: String

    private let accent = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 24)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ProtectedVaultActionButtonModifier: ViewModifier {
    let isProtectedVault: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isProtectedVault {
            content
                .buttonStyle(ProtectedVaultButtonStyle())
        } else {
            content.buttonStyle(.borderedProminent)
        }
    }
}

private struct ProtectedVaultButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    private let accent = Color(red: 0.20, green: 0.62, blue: 0.57)
    private let darkBackground = Color(red: 0.04, green: 0.18, blue: 0.16)
    private let lightBackground = Color(red: 0.08, green: 0.42, blue: 0.38)
    private let lightPressedBackground = Color(red: 0.06, green: 0.34, blue: 0.31)

    func makeBody(configuration: Configuration) -> some View {
        let isLight = colorScheme == .light
        let background = isLight
            ? (isEnabled
                ? (configuration.isPressed ? lightPressedBackground : lightBackground)
                : Color.secondary.opacity(0.18))
            : darkBackground.opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.45)
        let labelColor = isLight
            ? (isEnabled ? Color.white : Color.secondary)
            : accent.opacity(isEnabled ? 1 : 0.45)

        configuration.label
            .font(.headline)
            .foregroundStyle(labelColor)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 60)
            .background(
                background,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct ProtectedVaultSecurityCheck: Identifiable {
    let title: String
    let passed: Bool?

    var id: String { title }
}

private func matureProtectedVaultChecks() -> [ProtectedVaultSecurityCheck] {
    [
        .init(title: "Vault input is verified and unspent", passed: true),
        .init(title: "Destination matches the selected withdrawal path", passed: true),
        .init(title: "Amount and fee match the decoded transaction", passed: true),
        .init(title: "Covenant matches saved vault rules", passed: true),
        .init(title: "Covenant and fee policy verified", passed: true),
        .init(title: "Security delay has matured", passed: true)
    ]
}

struct ProtectedVaultSecurityChecksCard: View {
    let checks: [ProtectedVaultSecurityCheck]
    var showsTitle = true

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    private var usesRoomierSpacing: Bool { checks.count == 6 || checks.count == 8 }

    var body: some View {
        VStack(alignment: .leading, spacing: usesRoomierSpacing ? 16 : 12) {
            if showsTitle {
                Text("Security Checks")
                    .font(.title3.weight(.semibold))
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(checks.enumerated()), id: \.offset) { index, check in
                    if index > 0 {
                        Divider()
                            .padding(.vertical, usesRoomierSpacing ? 10 : 6)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        statusIcon(for: check.passed)
                            .frame(width: 20, height: 20)
                        Text(check.title)
                            .font(.subheadline)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
    }

    @ViewBuilder
    private func statusIcon(for passed: Bool?) -> some View {
        if let passed {
            Image(systemName: passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(passed ? accentColor : .red)
        } else {
            ProgressView()
                .controlSize(.small)
        }
    }
}

private struct ProtectedVaultRuleSelection {
    typealias RecoveryPath = ProtectedVault.RecoveryPath

    var approvedAddressCount = 1
    var approvedAddresses = (0..<1).map { _ in ProtectedVaultAddressDraft() }
    var fundingUTXOs: [WalletUTXO] = []
    var recoveryAddress = ProtectedVaultAddressDraft()
    var delayDays = 30
    var delayHours = 0
    var delayMinutes = 0
    var recoveryPath: RecoveryPath = .emergencyAnytime
    var scriptVersion = CovenantCreationPolicy.protectedScriptVersion
}

private func protectedVaultRuleSelection(from draft: ProtectedVaultSetupDraft) -> ProtectedVaultRuleSelection {
    let count = min(max(draft.approvedAddressCount, 1), 5)
    var approvedAddresses = draft.approvedAddresses.prefix(count).map(ProtectedVaultAddressDraft.init(address:))
    while approvedAddresses.count < count {
        approvedAddresses.append(ProtectedVaultAddressDraft())
    }
    return ProtectedVaultRuleSelection(
        approvedAddressCount: count,
        approvedAddresses: approvedAddresses,
        fundingUTXOs: [],
        recoveryAddress: ProtectedVaultAddressDraft(address: draft.recoveryAddress),
        delayDays: draft.delayDays,
        delayHours: draft.delayHours,
        delayMinutes: draft.delayMinutes,
        recoveryPath: draft.recoveryPath,
        scriptVersion: draft.effectiveScriptVersion
    )
}

private struct ProtectedVaultFundingFeeSelection: Equatable {
    var choice: VaultFundingFeeChoice = .normal
    var customFeeText = ""
}

enum SendTransactionType: String, CaseIterable, Identifiable, Codable, Hashable {
    case standard
    case privacyFocused
    case decoy

    var id: Self { self }
}

private struct VaultFundingRetryAlert: ViewModifier {
    @ObservedObject var coordinator: VaultFundingRetryCoordinator
    let retry: () -> Void

    func body(content: Content) -> some View {
        content
            .alert(coordinator.notice?.rawValue ?? "Funding retry failed", isPresented: Binding(
                get: { coordinator.notice != nil },
                set: { if !$0 { coordinator.notice = nil } }
            )) {
                if coordinator.notice == .failed {
                    Button("Retry", action: retry)
                    Button("Cancel", role: .cancel) { }
                } else {
                    Button("OK", role: .cancel) { }
                }
            }
            .onDisappear { coordinator.cancel() }
    }
}

@MainActor
private func retrySavedVaultFunding(id: UUID, profileID: UUID, type: VaultArchiveRecordType,
                                   coordinator: VaultFundingRetryCoordinator, store: ProtectedVaultStore,
                                   engine: KasSignerEngine, preferences: AppPreferences,
                                   walletStore: WalletStore, appLock: AppLockService,
                                   syncService: WalletSyncService, refresh: () async -> Void) async {
    let network = preferences.network
    let node = preferences.nodeConfiguration
    let context = VaultRefreshCoordinator.Context(network: network.rawValue, node: node)
    guard let profile = walletStore.profiles.first(where: { $0.id == profileID && $0.network == network.rawValue }) else {
        coordinator.notice = .failed; return
    }
    func checkContext() throws {
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profileID, selectedAccountID: walletStore.selectedProfileID)
    }
    await coordinator.retry(id: id, type: type, profile: profile, network: network,
        store: store, engine: engine, node: node, verifyContext: checkContext,
        authorize: { await appLock.authorizeTransactionBroadcast() }, onSubmitted: { attempt, transactionID in
            do {
                let summary = try await engine.summarizePSKB(attempt.signedPSKB, network: network)
                try checkContext()
                let changes = (summary.outputs ?? []).compactMap { output in
                    profile.changeAddresses.firstIndex { $0.caseInsensitiveCompare(output.address ?? "") == .orderedSame }
                }
                let walletSaved = walletStore.recordBroadcastedTransaction(profileID: profileID, transactionID: transactionID,
                    destination: attempt.vaultAddress, amountSompi: attempt.amountSompi, feeSompi: attempt.feeSompi,
                    committedChangeIndices: changes)
                let ownerSaved: Bool
                if type == .timeLocked, let index = store.timeLockedSetupDraft(id: id)?.ownerDerivationIndex {
                    ownerSaved = walletStore.recordSelectedReceiveAddress(profileID: profileID, index: Int(index))
                } else { ownerSaved = true }
                if !walletSaved || !ownerSaved || store.storageError != nil { coordinator.notice = .recordPending }
            } catch {
                coordinator.notice = .recordPending
            }
            guard (try? checkContext()) != nil else { return }
            await syncService.refreshAfterBroadcast(profileID: profileID, walletStore: walletStore,
                protectedVaultStore: store, engine: engine, preferences: preferences)
            guard (try? checkContext()) != nil else { return }
            await refresh()
        })
}

private struct ProtectedVaultDraftExitPrompt: ViewModifier {
    @Binding var isPresented: Bool
    let draftID: UUID?
    let makeDraft: () -> ProtectedVaultSetupDraft
    @State private var actionError: String?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        if draftID == nil {
                            dismiss()
                        } else {
                            isPresented = true
                        }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                }
            }
            .alert("Leave Vault Setup?", isPresented: $isPresented) {
                Button("Save as Draft") {
                    guard protectedVaultStore.saveSetupDraft(makeDraft()) else {
                        actionError = protectedVaultStore.storageError ?? "The draft could not be saved. Retry before leaving."
                        return
                    }
                    dismiss()
                }
                Button("Cancel Draft", role: .destructive) {
                    if let draftID, !protectedVaultStore.cancelProtectedDraft(id: draftID) {
                        actionError = protectedVaultStore.storageError ?? "This vault has funding activity and cannot be deleted as a draft."
                        return
                    }
                    dismiss()
                }
                Button("Keep Editing", role: .cancel) { }
            } message: {
                Text("Save your vault setup to continue later, or cancel and remove this draft.")
            }
            .alert("Draft Could Not Be Updated", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
                if protectedVaultStore.canRetryStorage {
                    Button("Retry Vault Storage") { _ = protectedVaultStore.retryStorage() }
                }
                Button("OK", role: .cancel) { actionError = nil }
            } message: { Text(actionError ?? "") }
    }
}

struct WalletHomeView: View {
    private struct VaultBroadcastReceipt: Identifiable {
        let id = UUID()
        let returnContext: VaultBroadcastReturnContext
        var vaultID: UUID { returnContext.vaultID }
        let transactionID: String
        let localRecordWarning: String?
    }

    private struct TimeLockedBroadcastReceipt: Identifiable {
        let id = UUID()
        let draftID: UUID
        let profileID: UUID
        let transactionID: String
        let localRecordWarning: String?
    }

    private struct TestnetBroadcastReceipt: Identifiable {
        let id = UUID()
        let transactionID: String
    }

    private enum WalletHomeAlert {
        case mainnetProgrammableUTXO
        case vaultRecordWarning(String)

        var title: String {
            switch self {
            case .mainnetProgrammableUTXO:
                return "Account Network Mismatch"
            case .vaultRecordWarning:
                return "Local Record Needs Attention"
            }
        }

        var message: String {
            switch self {
            case .mainnetProgrammableUTXO:
                return "Select the account’s network to continue."
            case .vaultRecordWarning(let warning):
                return warning
            }
        }
    }

    private enum VaultListItem: Identifiable {
        case vault(ProtectedVault)
        case setupDraft(ProtectedVaultSetupDraft)
        case timeLockedSetupDraft(TimeLockedVaultSetupDraft)

        var id: UUID {
            switch self {
            case .vault(let vault): vault.id
            case .setupDraft(let draft): draft.id
            case .timeLockedSetupDraft(let draft): draft.id
            }
        }

        var createdAt: Date {
            switch self {
            case .vault(let vault): vault.createdAt
            case .setupDraft(let draft): draft.createdAt
            case .timeLockedSetupDraft(let draft): draft.createdAt
            }
        }
    }

    private enum WalletRoute: Hashable {
        case receive(UUID)
        case programmableUTXOTypes(UUID)
        case programmableUTXOSettings(UUID)
        case timeLockedUTXORules(UUID)
        case timeLockedSetupDraft(UUID, isArchived: Bool)
        case protectedVaultRules(UUID)
        case protectedVaultSetupDraft(UUID)
        case protectedVaultDetail(UUID, isArchived: Bool, showPendingWithdrawal: Bool = true)
        case spendProtectedVault(UUID)
        case fundProtectedVault(UUID)
        case reviewVaultFunding(ProtectedVaultFundingSession)
    }

    @State private var navigationPath = NavigationPath()
    @State private var vaultBroadcastReceipt: VaultBroadcastReceipt?
    @State private var timeLockedBroadcastReceipt: TimeLockedBroadcastReceipt?
    @State private var testnetBroadcastReceipt: TestnetBroadcastReceipt?
    @State private var showingSendFlow = false
    @State private var protectedVaultFundingSelections: [UUID: [WalletUTXO]] = [:]
    @State private var protectedVaultFundingFeeSelections: [UUID: ProtectedVaultFundingFeeSelection] = [:]
    @Environment(\.legibilityWeight) private var legibilityWeight
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var priceService: PriceService
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @State private var showingAddWallet = false
    @State private var walletHomeAlert: WalletHomeAlert?
    @State private var showingSecondaryCurrency = false
    @State private var showingCurrencyConverter = false
    @State private var currencyConverterDetent: PresentationDetent = .fraction(0.54)
    @State private var contextVault: ProtectedVault?
    @State private var contextProtectedVaultSetupDraft: ProtectedVaultSetupDraft?
    @State private var contextTimeLockedDraft: TimeLockedVaultSetupDraft?
    @State private var contextVaultRenameText = ""
    @State private var showingContextVaultRename = false
    @State private var showingContextVaultRemoval = false
    @State private var vaultActionError: String?
    @State private var isArchivedVaultsExpanded = false

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                if let profile = walletStore.selectedProfile {
                    walletContent(profile)
                } else {
                    ContentUnavailableView {
                        Label("No Account", systemImage: "wallet.pass")
                    } description: {
                        Text(preferences.network == .testnet10
                             ? "Add a Testnet 10 account to receive TKAS."
                             : "Import the public wallet data exported by KasSigner. Private keys remain on the signing device.")
                    } actions: {
                        Button("Add Account") { showingAddWallet = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle(walletStore.selectedProfile == nil ? "KasSigner-iOS" : "")
            .navigationBarTitleDisplayMode(walletStore.selectedProfile == nil ? .large : .inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAddWallet = true } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(isPresented: $showingAddWallet) {
                AddWalletView()
            }
            .sheet(isPresented: $showingCurrencyConverter) {
                NavigationStack {
                    KaspaPriceDetail(
                        priceService: priceService,
                        preferences: preferences,
                        accentColor: Color(red: 0.20, green: 0.62, blue: 0.57),
                        showsOnlyConverter: true,
                        onConverterModeChange: { isManual in
                            withAnimation(.easeInOut(duration: 0.25)) {
                                currencyConverterDetent = isManual
                                    ? .fraction(0.62)
                                    : .fraction(0.54)
                            }
                        }
                    )
                }
                .presentationDetents(
                    [.fraction(0.54), .fraction(0.62)],
                    selection: $currencyConverterDetent
                )
                .presentationDragIndicator(.visible)
            }
            .alert(
                walletHomeAlert?.title ?? "",
                isPresented: Binding(
                    get: { walletHomeAlert != nil },
                    set: { if !$0 { walletHomeAlert = nil } }
                )
            ) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(walletHomeAlert?.message ?? "")
            }
            .task {
                async let walletRefresh: Void = refreshSelectedWallet(force: false)
                async let priceRefresh: Void = priceService.refresh(preferences: preferences)
                _ = await (walletRefresh, priceRefresh)
            }
            .navigationDestination(for: WalletRoute.self) { route in
                switch route {
                case .receive(let profileID):
                    if let profile = walletStore.profiles.first(where: { $0.id == profileID }) {
                        ReceiveView(profile: profile)
                    } else {
                        ContentUnavailableView(
                            "Account Unavailable",
                            systemImage: "wallet.pass",
                            description: Text("Return to the Wallet screen and select an account.")
                        )
                    }
                case .programmableUTXOTypes(let profileID):
                    if let profile = walletStore.profiles.first(where: { $0.id == profileID }) {
                        if profile.network == preferences.network.rawValue {
                            programmableUTXOTypeSelection(profile)
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        unavailableAccountView
                    }
                case .programmableUTXOSettings(let profileID):
                    if let profile = walletStore.profiles.first(where: { $0.id == profileID }) {
                        if profile.network == preferences.network.rawValue {
                            programmableUTXOSettings(profile)
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        unavailableAccountView
                    }
                case .timeLockedUTXORules(let profileID):
                    if let profile = walletStore.profiles.first(where: { $0.id == profileID }) {
                        if profile.network == preferences.network.rawValue {
                            TimeLockedUTXORulesView(
                                profile: profile,
                                onFundingComplete: presentTimeLockedBroadcast
                            )
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        unavailableAccountView
                    }
                case .timeLockedSetupDraft(let draftID, let isArchived):
                    if let draft = protectedVaultStore.timeLockedSetupDraft(id: draftID),
                       let profile = walletStore.profiles.first(where: { $0.id == draft.profileID }) {
                        if profile.network == preferences.network.rawValue {
                            TimeLockedVaultSetupDraftResumeView(
                                draft: draft,
                                profile: profile,
                                isArchived: isArchived,
                                onFundingComplete: presentTimeLockedBroadcast
                            )
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        ContentUnavailableView("Draft Unavailable", systemImage: "doc.text.magnifyingglass")
                    }
                case .protectedVaultRules(let profileID):
                    if let profile = walletStore.profiles.first(where: { $0.id == profileID }) {
                        if profile.network == preferences.network.rawValue {
                            ProtectedVaultRulesView(profile: profile) { vault, selectedUTXOs, feeSelection in
                                protectedVaultFundingSelections[vault.id] = selectedUTXOs
                                protectedVaultFundingFeeSelections[vault.id] = feeSelection
                                var fundingPreferences = vault.fundingPreferences ?? ProtectedVaultFundingPreferences()
                                fundingPreferences.feeChoiceRawValue = feeSelection.choice.rawValue
                                fundingPreferences.customFeeText = feeSelection.customFeeText
                                navigationPath.append(WalletRoute.reviewVaultFunding(.init(
                                    vault: vault, selectedUTXOs: selectedUTXOs, preferences: fundingPreferences)))
                            }
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        unavailableAccountView
                    }
                case .protectedVaultSetupDraft(let draftID):
                    if let draft = protectedVaultStore.setupDraft(id: draftID),
                       let profile = walletStore.profiles.first(where: { $0.id == draft.profileID }) {
                        if profile.network == preferences.network.rawValue {
                            ProtectedVaultSetupDraftResumeView(draft: draft, profile: profile) { vault, selectedUTXOs, feeSelection in
                                protectedVaultFundingSelections[vault.id] = selectedUTXOs
                                protectedVaultFundingFeeSelections[vault.id] = feeSelection
                                var fundingPreferences = vault.fundingPreferences ?? ProtectedVaultFundingPreferences()
                                fundingPreferences.feeChoiceRawValue = feeSelection.choice.rawValue
                                fundingPreferences.customFeeText = feeSelection.customFeeText
                                navigationPath.append(WalletRoute.reviewVaultFunding(.init(
                                    vault: vault, selectedUTXOs: selectedUTXOs, preferences: fundingPreferences)))
                            }
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        ContentUnavailableView("Draft Unavailable", systemImage: "doc.text.magnifyingglass")
                    }
                case .protectedVaultDetail(let vaultID, let isArchived, let showPendingWithdrawal):
                    if let vault = protectedVaultStore.vaults.first(where: { $0.id == vaultID }),
                       let profile = walletStore.profiles.first(where: { $0.id == vault.profileID }) {
                        if profile.network == preferences.network.rawValue {
                            Group {
                                if vault.status == .pendingWithdrawal && !isArchived && showPendingWithdrawal {
                                    TestnetProtectedVaultSpendView(vaultID: vaultID) { transactionID, warning, startedDelay in
                                        if startedDelay {
                                            showDelayProgress(vaultID: vaultID, warning: warning)
                                        } else {
                                            presentVaultBroadcast(vaultID: vaultID, profile: profile, transactionID: transactionID, warning: warning)
                                        }
                                    }
                                } else {
                                    ProtectedVaultDetailView(vault: vault, isArchived: isArchived) {
                                        navigationPath.append(WalletRoute.fundProtectedVault(vaultID))
                                    } onSpend: {
                                        navigationPath.append(WalletRoute.spendProtectedVault(vaultID))
                                    }
                                }
                            }
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        ContentUnavailableView("Vault Unavailable", systemImage: "lock.slash")
                    }
                case .spendProtectedVault(let vaultID):
                    if let vault = protectedVaultStore.vaults.first(where: { $0.id == vaultID }),
                       let profile = walletStore.profiles.first(where: { $0.id == vault.profileID }),
                       profile.network == preferences.network.rawValue {
                        TestnetProtectedVaultSpendView(vaultID: vaultID) { transactionID, warning, startedDelay in
                            if startedDelay {
                                showDelayProgress(vaultID: vaultID, warning: warning)
                            } else {
                                presentVaultBroadcast(vaultID: vaultID, profile: profile, transactionID: transactionID, warning: warning)
                            }
                        }
                    } else {
                        ContentUnavailableView("Vault Unavailable", systemImage: "lock.slash")
                    }
                case .fundProtectedVault(let vaultID):
                    if let vault = protectedVaultStore.vaults.first(where: { $0.id == vaultID }),
                       let profile = walletStore.profiles.first(where: { $0.id == vault.profileID }) {
                        if profile.network == preferences.network.rawValue {
                            if vault.status == .localDraft {
                                VaultFundingUTXOSelectionView(
                                    vault: vault,
                                    profile: profile,
                                    initialFeeSelection: protectedVaultFundingFeeSelections[vaultID]
                                        ?? ProtectedVaultFundingFeeSelection(),
                                    onBroadcast: { transactionID, warning in
                                        presentVaultBroadcast(vaultID: vaultID, profile: profile, transactionID: transactionID, warning: warning)
                                    }
                                )
                            } else {
                                FundProtectedVaultView(
                                    vault: vault,
                                    profile: profile,
                                    selectedUTXOs: protectedVaultFundingSelections[vaultID],
                                    initialFeeSelection: protectedVaultFundingFeeSelections[vaultID]
                                        ?? ProtectedVaultFundingFeeSelection(),
                                    onBroadcast: { transactionID, warning in
                                        presentVaultBroadcast(vaultID: vaultID, profile: profile, transactionID: transactionID, warning: warning)
                                    }
                                )
                            }
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        ContentUnavailableView("Vault Unavailable", systemImage: "lock.slash")
                    }
                case .reviewVaultFunding(let session):
                    let vaultID = session.vault.id
                    let vault = protectedVaultStore.vaults.first(where: { $0.id == vaultID }) ?? session.vault
                    if let profile = walletStore.profiles.first(where: { $0.id == vault.profileID }) {
                        if profile.network == preferences.network.rawValue {
                            ReviewVaultFundingView(
                                vault: vault,
                                profile: profile,
                                selectedUTXOs: session.selectedUTXOs,
                                initialFeeSelection: ProtectedVaultFundingFeeSelection(
                                    choice: VaultFundingFeeChoice(rawValue: session.preferences.feeChoiceRawValue) ?? .normal,
                                    customFeeText: session.preferences.customFeeText),
                                onDraftBuilt: { builtVault in
                                    if !protectedVaultStore.vaults.contains(where: { $0.id == builtVault.id }) {
                                        guard let index = builtVault.ownerDerivationIndex,
                                              walletStore.reserveReceiveAddress(
                                                profileID: builtVault.profileID,
                                                index: index
                                              ) else { return false }
                                        guard protectedVaultStore.add(builtVault) else {
                                            return false
                                        }
                                    } else if !protectedVaultStore.updateLocalFundingDraft(builtVault) {
                                        return false
                                    }
                                    guard protectedVaultStore.removeSetupDraft(id: builtVault.id) else { return false }
                                    return true
                                },
                                onBroadcast: { transactionID, warning in
                                    presentVaultBroadcast(vaultID: vaultID, profile: profile, transactionID: transactionID, warning: warning)
                                }
                            )
                        } else {
                            vaultNetworkUnavailableView
                        }
                    } else {
                        ContentUnavailableView(
                            "Funding Selection Unavailable",
                            systemImage: "square.stack.3d.up.slash",
                            description: Text("Return to the vault setup and select the funding UTXOs again.")
                        )
                    }
                }
            }
        }
        .confirmationDialog(
            contextVaultRemovalTitle,
            isPresented: $showingContextVaultRemoval,
            titleVisibility: .visible
        ) {
            Button(contextVaultRemovalAction, role: contextVaultRemovalIsDelete ? .destructive : nil) {
                let saved: Bool
                if let contextVault {
                    saved = contextVault.status == .localDraft
                        ? protectedVaultStore.cancelProtectedDraft(id: contextVault.id)
                        : protectedVaultStore.setArchived(true, for: contextVault.id, type: .protected)
                } else if let contextTimeLockedDraft {
                    saved = contextTimeLockedDraft.fundingTransactionID == nil
                        ? protectedVaultStore.removeTimeLockedSetupDraft(id: contextTimeLockedDraft.id)
                        : protectedVaultStore.setArchived(true, for: contextTimeLockedDraft.id, type: .timeLocked)
                } else if let contextProtectedVaultSetupDraft {
                    saved = protectedVaultStore.cancelProtectedDraft(id: contextProtectedVaultSetupDraft.id)
                } else { saved = true }
                guard saved else {
                    vaultActionError = protectedVaultStore.storageError ?? "The vault changed and could not be removed. Refresh its status before trying again."
                    return
                }
                contextVault = nil
                contextTimeLockedDraft = nil
                contextProtectedVaultSetupDraft = nil
            }
        } message: {
            Text(contextVaultRemovalMessage)
        }
        .alert("Vault Could Not Be Updated", isPresented: Binding(get: { vaultActionError != nil }, set: { if !$0 { vaultActionError = nil } })) {
            Button("OK", role: .cancel) { vaultActionError = nil }
        } message: { Text(vaultActionError ?? "") }
        .alert("Rename Vault", isPresented: $showingContextVaultRename) {
            TextField("Vault name", text: $contextVaultRenameText)
                .textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) {
                contextVault = nil
                contextTimeLockedDraft = nil
                contextProtectedVaultSetupDraft = nil
            }
            Button("Save") {
                if let contextVault {
                    protectedVaultStore.rename(id: contextVault.id, to: contextVaultRenameText)
                }
                if let contextTimeLockedDraft {
                    protectedVaultStore.renameTimeLockedVault(id: contextTimeLockedDraft.id, to: contextVaultRenameText)
                }
                contextVault = nil
                contextTimeLockedDraft = nil
                contextProtectedVaultSetupDraft = nil
            }
            .disabled(contextVaultRenameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Choose a name for this vault.")
        }
        .fullScreenCover(item: $vaultBroadcastReceipt) { receipt in
            BroadcastSuccessView(
                transactionID: receipt.transactionID,
                localRecordWarning: receipt.localRecordWarning
            ) {
                let vault = protectedVaultStore.vaults.first { $0.id == receipt.vaultID }
                if receipt.returnContext.canReturn(to: vault, selectedProfileID: walletStore.selectedProfileID,
                    network: preferences.network.rawValue) {
                    navigateToVaultStatus(receipt.vaultID)
                }
                vaultBroadcastReceipt = nil
            }
        }
        .fullScreenCover(item: $timeLockedBroadcastReceipt) { receipt in
            BroadcastSuccessView(
                transactionID: receipt.transactionID,
                localRecordWarning: receipt.localRecordWarning
            ) {
                timeLockedBroadcastReceipt = nil
                if hasSavedTimeLockedFunding(receipt.transactionID, draftID: receipt.draftID) {
                    navigateToTimeLockedVaultStatus(draftID: receipt.draftID, profileID: receipt.profileID)
                }
            }
        }
        .fullScreenCover(item: $testnetBroadcastReceipt) { receipt in
            BroadcastSuccessView(
                transactionID: receipt.transactionID,
                fadesOnDone: true,
                onDoneStarted: { showingSendFlow = false },
                onDone: { testnetBroadcastReceipt = nil }
            )
        }
        .onChange(of: walletStore.selectedProfileID) { oldValue, newValue in
            guard oldValue != newValue else { return }
            showingSendFlow = false
            navigationPath = NavigationPath()
        }
        .onReceive(NotificationCenter.default.publisher(for: .protectedVaultFundingCompleted)) { note in
            guard let vaultID = note.object as? UUID,
                  protectedVaultStore.vaults.contains(where: { $0.id == vaultID })
            else { return }
            navigateToVaultStatus(vaultID)
        }
    }

    private func presentVaultBroadcast(vaultID: UUID, profile: WalletProfile, transactionID: String, warning: String?) {
        vaultBroadcastReceipt = VaultBroadcastReceipt(
            returnContext: .init(vaultID: vaultID, profileID: profile.id, network: profile.network),
            transactionID: transactionID,
            localRecordWarning: warning
        )
    }

    private func presentTimeLockedBroadcast(
        draftID: UUID, profileID: UUID, transactionID: String, warning: String?
    ) {
        timeLockedBroadcastReceipt = TimeLockedBroadcastReceipt(
            draftID: draftID,
            profileID: profileID,
            transactionID: transactionID,
            localRecordWarning: warning
        )
    }

    private func presentTestnetBroadcast(transactionID: String) {
        // Keep the existing Testnet presentation and also handle native Tangem Mainnet sends.
        guard preferences.network == .testnet10 || walletStore.selectedProfile?.isTangemWallet == true else { return }
        testnetBroadcastReceipt = TestnetBroadcastReceipt(transactionID: transactionID)
    }

    private func hasSavedTimeLockedFunding(_ transactionID: String, draftID: UUID) -> Bool {
        protectedVaultStore.timeLockedSetupDraft(id: draftID)?.fundingTransactionID
            == transactionID
    }

    private func navigateToVaultStatus(_ vaultID: UUID, showPendingWithdrawal: Bool = false) {
        guard let profileID = protectedVaultStore.vaults.first(where: { $0.id == vaultID })?.profileID
        else { return }
        navigationPath = NavigationPath()
        navigationPath.append(WalletRoute.programmableUTXOTypes(profileID))
        navigationPath.append(WalletRoute.protectedVaultDetail(vaultID, isArchived: false, showPendingWithdrawal: showPendingWithdrawal))
    }

    private func navigateToTimeLockedVaultStatus(draftID: UUID, profileID: UUID) {
        guard protectedVaultStore.timeLockedSetupDraft(id: draftID)?.profileID == profileID else { return }
        navigationPath = NavigationPath()
        navigationPath.append(WalletRoute.programmableUTXOTypes(profileID))
        navigationPath.append(WalletRoute.timeLockedSetupDraft(draftID, isArchived: false))
    }

    private func showDelayProgress(vaultID: UUID, warning: String?) {
        navigateToVaultStatus(vaultID, showPendingWithdrawal: true)
        if let warning {
            walletHomeAlert = .vaultRecordWarning(warning)
        }
    }

    private func walletContent(_ profile: WalletProfile) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("KasSigner-iOS")
                    .foregroundStyle(.primary)
                    .font(.largeTitle.weight(.bold))
                    .offset(y: -12)
                    .padding(.bottom, -10)

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        Text(profile.name)
                            .font(.headline)

                        Spacer()
                    }

                    Button {
                        guard preferences.network == .mainnet else { return }
                        showingSecondaryCurrency.toggle()
                        if showingSecondaryCurrency {
                            Task {
                                await priceService.refresh(preferences: preferences)
                            }
                        }
                    } label: {
                        HStack(alignment: .center, spacing: 9) {
                            Text(balanceDisplayText)
                                .font(
                                    .system(
                                        size: 42,
                                        weight: legibilityWeight == .bold ? .medium : .semibold,
                                        design: .rounded
                                    )
                                )
                                .lineLimit(1)
                                .minimumScaleFactor(0.48)
                                .allowsTightening(true)
                                .layoutPriority(1)

                            if preferences.network == .mainnet && !balanceUnitText.isEmpty {
                                VStack(spacing: -3) {
                                    Image(systemName: "arrow.left")
                                    Image(systemName: "arrow.right")
                                }
                                .font(.system(size: 14, weight: .bold))
                                .frame(width: 22, height: 28)
                                .symbolRenderingMode(.monochrome)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .contentTransition(.numericText())
                    .sensoryFeedback(.selection, trigger: showingSecondaryCurrency)
                    .accessibilityLabel(balanceAccessibilityLabel)
                    .accessibilityHint(preferences.network == .mainnet
                        ? "Double tap to switch between KAS and \(preferences.secondaryCurrency.displayName)."
                        : "Testnet 10 balance")
                    Button {
                        copyWalletHomeReceiveAddress(for: profile)
                    } label: {
                        Text(walletHomeReceiveAddress(for: profile))
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .disabled(profile.receiveAddresses.isEmpty)
                    .accessibilityHint("Copies the full receive address")
                }

                HStack(spacing: 10) {
                    NavigationLink(value: WalletRoute.receive(profile.id)) {
                        compactActionLabel("Receive", systemImage: "arrow.down")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        showingSendFlow = true
                    } label: {
                        compactActionLabel("Send", systemImage: "arrow.up")
                    }
                    .buttonStyle(.bordered)
                }

                let activeVaultCount = protectedVaultStore.vaults(for: profile.id)
                    .filter { $0.status != .spent }.count
                    + protectedVaultStore.setupDrafts(for: profile.id).count
                    + protectedVaultStore.timeLockedSetupDrafts(for: profile.id)
                        .filter { $0.step != .spent }.count

                Button {
                    navigationPath.append(WalletRoute.programmableUTXOTypes(profile.id))
                } label: {
                    Text("Create Programmable UTXO")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.bordered)
                .disabled(profile.isTangemWallet)
                .disabled(profile.isKip22Wallet)
                .overlay(alignment: .topTrailing) {
                    if preferences.showsProgrammableUTXOBadge && activeVaultCount > 0 {
                        Text(activeVaultCount > 99 ? "99+" : String(activeVaultCount))
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(Color(red: 0.20, green: 0.62, blue: 0.57), in: Capsule())
                            .offset(x: 6, y: -6)
                            .allowsHitTesting(false)
                            .accessibilityLabel("\(activeVaultCount) active vaults")
                    }
                }
                if preferences.network == .testnet10 && syncService.snapshot == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        if case .failed(let message) = syncService.state {
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        } else if syncService.state == .syncing {
                            ProgressView("Connecting to Testnet 10…")
                        } else {
                            Text("Testnet 10 balance has not loaded yet.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("Retry Testnet Sync") {
                            Task { await refreshSelectedWallet(force: true) }
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
                if syncService.isCheckingHistoricalAddresses {
                    Label("Checking historical address coverage…", systemImage: "arrow.triangle.2.circlepath")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let coverageMessage = historicalCoverageMessage(for: profile) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Address coverage", systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                        Text(coverageMessage)
                            .font(.footnote)
                        if syncService.historicalDiscoveryError != nil {
                            Button("Retry check") {
                                Task {
                                    await syncService.refresh(
                                        .init(reason: .manual, work: [.historicalAddresses]),
                                        profile: profile,
                                        walletStore: walletStore,
                                        engine: engine,
                                        preferences: preferences
                                    )
                                }
                            }
                            .font(.footnote.weight(.semibold))
                        }
                    }
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
                }

                if let snapshot = syncService.snapshot {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("UTXOs", value: "\(snapshot.balance.utxoCount)")
                        TimelineView(.periodic(from: .now, by: 9)) { context in
                            LabeledContent("Last refreshed", value: relativeAge(from: snapshot.syncedAt, now: context.date))
                        }
                    }
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if preferences.showsCurrencyConverterInWallet {
                        Button {
                            currencyConverterDetent = .fraction(0.54)
                            showingCurrencyConverter = true
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Currency Converter")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text("Spot Price")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 8)

                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.headline)
                                    .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                            }
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                .thinMaterial,
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                        .buttonStyle(SubtlePressButtonStyle())
                        .accessibilityHint("Opens the KAS and USD currency converter")
                    }
                } else if syncService.state == .syncing {
                    HStack(spacing: 8) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)

                        Text("Connecting...")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
            .padding()
        }
        .refreshable {
            await refreshSelectedWallet(force: true)
        }
        .navigationDestination(isPresented: $showingSendFlow) {
            SendTransactionTypeSelectionView(
                profile: profile,
                showingSendFlow: $showingSendFlow,
                onTestnetBroadcast: presentTestnetBroadcast
            )
        }
        .onChange(of: showingSendFlow) { _, isShowing in
            if !isShowing {
                walletStore.cancelSendSession(profileID: profile.id)
                coinControlStore.clearSelection()
            }
        }
    }

    private var vaultNetworkUnavailableView: some View {
        ContentUnavailableView(
            "Account Network Mismatch",
            systemImage: "lock.shield",
            description: Text("Select the account’s network to continue.")
        )
    }

    private func programmableUTXOTypeSelection(_ profile: WalletProfile) -> some View {
        List {
            if let storageError = protectedVaultStore.storageError {
                Section {
                    Label(storageError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    if protectedVaultStore.canRetryStorage {
                        Button("Retry Vault Storage") {
                            if protectedVaultStore.retryStorage() {
                                Task { await protectedVaultStore.refreshProgrammableUTXOs(profile: profile, engine: engine, preferences: preferences) }
                            }
                        }
                    }
                }
            }
            Section("Types") {
                NavigationLink(value: WalletRoute.timeLockedUTXORules(profile.id)) {
                    Label {
                        Text("New Time-Lock Vault")
                    } icon: {
                        Image(systemName: "clock.badge.checkmark")
                            .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                    }
                }

                NavigationLink(value: WalletRoute.protectedVaultRules(profile.id)) {
                    Label("New Protected Vault", systemImage: "lock.shield")
                        .imageScale(.large)
                }
                .disabled(protectedVaultStore.storageError != nil)
            }
            .disabled(profile.network != preferences.network.rawValue || protectedVaultStore.storageError != nil)

            Section("Vaults") {
                let vaults = protectedVaultStore.vaults(for: profile.id)
                    .filter { $0.archivedAt == nil }
                let setupDrafts = protectedVaultStore.setupDrafts(for: profile.id)
                let timeLockedDrafts = protectedVaultStore.timeLockedSetupDrafts(for: profile.id)
                    .filter { $0.archivedAt == nil }
                if vaults.isEmpty && setupDrafts.isEmpty && timeLockedDrafts.isEmpty {
                    Label("No Active Vaults", systemImage: "lock.open")
                    .foregroundStyle(.secondary)
                }
                let items = (vaults.map(VaultListItem.vault)
                    + setupDrafts.map(VaultListItem.setupDraft)
                    + timeLockedDrafts.map(VaultListItem.timeLockedSetupDraft))
                    .sorted { lhs, rhs in
                        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }

                ForEach(items) { item in
                    switch item {
                    case .vault(let vault):
                        Button {
                            navigationPath.append(WalletRoute.protectedVaultDetail(vault.id, isArchived: false))
                        } label: {
                            vaultNavigationLabel { activeVaultCard(vault) }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button {
                                contextProtectedVaultSetupDraft = nil
                                contextTimeLockedDraft = nil
                                contextVault = vault
                                contextVaultRenameText = vault.displayName
                                showingContextVaultRename = true
                            } label: {
                                Label("Rename Vault", systemImage: "pin")
                            }

                            Button(role: vault.status == .localDraft ? .destructive : nil) {
                                contextProtectedVaultSetupDraft = nil
                                contextTimeLockedDraft = nil
                                contextVault = vault
                                showingContextVaultRemoval = true
                            } label: {
                                if vault.status == .localDraft {
                                    Label("Delete Vault Draft", systemImage: "trash")
                                } else {
                                    Label("Archive Vault", systemImage: "archivebox")
                                }
                            }
                        }
                    case .setupDraft(let draft):
                        Button {
                            navigationPath.append(WalletRoute.protectedVaultSetupDraft(draft.id))
                        } label: {
                            vaultNavigationLabel { setupDraftCard(draft) }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button(role: .destructive) {
                                contextVault = nil
                                contextTimeLockedDraft = nil
                                contextProtectedVaultSetupDraft = draft
                                showingContextVaultRemoval = true
                            } label: {
                                Label("Delete Vault Draft", systemImage: "trash")
                            }
                        }
                    case .timeLockedSetupDraft(let draft):
                        Button {
                            navigationPath.append(WalletRoute.timeLockedSetupDraft(draft.id, isArchived: false))
                        } label: {
                            vaultNavigationLabel { timeLockedSetupDraftCard(draft) }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            if draft.fundingTransactionID != nil {
                                Button {
                                    contextVault = nil
                                    contextProtectedVaultSetupDraft = nil
                                    contextTimeLockedDraft = draft
                                    contextVaultRenameText = draft.displayName
                                    showingContextVaultRename = true
                                } label: {
                                    Label("Rename Vault", systemImage: "pin")
                                }

                                Button {
                                    contextVault = nil
                                    contextProtectedVaultSetupDraft = nil
                                    contextTimeLockedDraft = draft
                                    showingContextVaultRemoval = true
                                } label: {
                                    Label("Archive Vault", systemImage: "archivebox")
                                }
                            } else {
                                Button(role: .destructive) {
                                    contextVault = nil
                                    contextProtectedVaultSetupDraft = nil
                                    contextTimeLockedDraft = draft
                                    showingContextVaultRemoval = true
                                } label: {
                                    Label("Delete Vault Draft", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }

            Section {
                NavigationLink(value: WalletRoute.programmableUTXOSettings(profile.id)) {
                    Text("Settings")
                }
            }

        }
        .navigationTitle("Programmable UTXOs")
        .task(id: profile.id) {
            await protectedVaultStore.refreshProgrammableUTXOs(profile: profile, engine: engine, preferences: preferences)
        }
        .refreshable {
            await protectedVaultStore.refreshProgrammableUTXOs(profile: profile, engine: engine, preferences: preferences)
        }
        .navigationBarTitleDisplayMode(.large)

    }

    private func programmableUTXOSettings(_ profile: WalletProfile) -> some View {
        List {
            Section {
                Toggle("Badge Alerts", isOn: $preferences.showsProgrammableUTXOBadge)
            }

            Section {
                DisclosureGroup(isExpanded: $isArchivedVaultsExpanded) {
                    let archivedProtectedVaults = protectedVaultStore.vaults(for: profile.id)
                        .filter { $0.archivedAt != nil }
                    let archivedTimeLockedVaults = protectedVaultStore.timeLockedSetupDrafts(for: profile.id)
                        .filter { $0.archivedAt != nil && $0.fundingTransactionID != nil }
                    let archivedItems = (archivedProtectedVaults.map(VaultListItem.vault)
                        + archivedTimeLockedVaults.map(VaultListItem.timeLockedSetupDraft))
                        .sorted { lhs, rhs in
                            VaultLastOpenedOrder.precedes(
                                id: lhs.id,
                                createdAt: lhs.createdAt,
                                lastOpenedAt: protectedVaultStore.lastOpenedAt(id: lhs.id, profileID: profile.id),
                                id: rhs.id,
                                createdAt: rhs.createdAt,
                                lastOpenedAt: protectedVaultStore.lastOpenedAt(id: rhs.id, profileID: profile.id)
                            )
                        }

                    if archivedItems.isEmpty {
                        ContentUnavailableView(
                            "No Archived Vaults",
                            systemImage: "archivebox",
                            description: Text("Archived vaults will appear here.")
                        )
                        .frame(maxWidth: .infinity)
                        .listRowSeparator(.hidden)
                    } else {
                        ForEach(archivedItems) { item in
                            switch item {
                            case .vault(let vault):
                                Button {
                                    openVault(.protectedVaultDetail(vault.id, isArchived: true), itemID: vault.id, profileID: vault.profileID)
                                } label: {
                                    vaultNavigationLabel { activeVaultCard(vault) }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        contextVault = vault
                                        contextTimeLockedDraft = nil
                                        contextProtectedVaultSetupDraft = nil
                                        contextVaultRenameText = vault.displayName
                                        showingContextVaultRename = true
                                    } label: {
                                        Label("Rename Vault", systemImage: "pin")
                                    }
                                    Button {
                                        if !protectedVaultStore.setArchived(false, for: vault.id, type: .protected) {
                                            vaultActionError = protectedVaultStore.storageError ?? "The vault could not be restored. Try again."
                                        }
                                    } label: {
                                        Label("Restore Vault", systemImage: "arrow.uturn.backward")
                                    }
                                }
                            case .timeLockedSetupDraft(let draft):
                                Button {
                                    openVault(.timeLockedSetupDraft(draft.id, isArchived: true), itemID: draft.id, profileID: draft.profileID)
                                } label: {
                                    vaultNavigationLabel { timeLockedSetupDraftCard(draft) }
                                }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button {
                                        contextVault = nil
                                        contextProtectedVaultSetupDraft = nil
                                        contextTimeLockedDraft = draft
                                        contextVaultRenameText = draft.displayName
                                        showingContextVaultRename = true
                                    } label: {
                                        Label("Rename Vault", systemImage: "pin")
                                    }
                                    Button {
                                        if !protectedVaultStore.setArchived(false, for: draft.id, type: .timeLocked) {
                                            vaultActionError = protectedVaultStore.storageError ?? "The vault could not be restored. Try again."
                                        }
                                    } label: {
                                        Label("Restore Vault", systemImage: "arrow.uturn.backward")
                                    }
                                }
                            case .setupDraft:
                                EmptyView()
                            }
                        }
                    }
                } label: {
                    Text("Archived")
                        .font(.body)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .tint(.secondary)
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var contextVaultRemovalTitle: String {
        if contextProtectedVaultSetupDraft != nil { return "Delete this vault draft?" }
        if let draft = contextTimeLockedDraft {
            return draft.fundingTransactionID == nil
                ? "Delete this vault draft?"
                : "Archive this Time-Locked Vault?"
        }
        guard let contextVault else { return "Archive this vault?" }
        return contextVault.status == .localDraft ? "Delete this vault draft?" : "Archive this vault?"
    }

    private var contextVaultRemovalAction: String {
        if contextProtectedVaultSetupDraft != nil { return "Delete Draft" }
        if let draft = contextTimeLockedDraft {
            return draft.fundingTransactionID == nil ? "Delete Draft" : "Archive Vault"
        }
        return contextVault?.status == .localDraft ? "Delete Draft" : "Archive Vault"
    }

    private var contextVaultRemovalIsDelete: Bool {
        if contextProtectedVaultSetupDraft != nil { return true }
        if let draft = contextTimeLockedDraft { return draft.fundingTransactionID == nil }
        return contextVault?.status == .localDraft
    }

    private var contextVaultRemovalMessage: String {
        if contextProtectedVaultSetupDraft != nil {
            return "This deletes the unfunded Protected Vault setup draft from this app."
        }
        if let draft = contextTimeLockedDraft {
            return draft.fundingTransactionID == nil
                ? "This deletes the unfunded Time-Locked Vault setup draft from this app."
                : "Archiving hides this vault from Active Vaults. Its saved details remain available in Archived, and no on-chain funds are moved or recovered."
        }
        guard let contextVault else { return "Archiving hides this vault from Active Vaults and keeps its saved details in Archived. It does not move or recover funds." }
        if contextVault.status == .localDraft {
            return "This deletes the unfunded vault setup draft from this app."
        }
        return "Archiving hides this vault from Active Vaults. Its saved details remain available in Archived, and no on-chain funds are moved or recovered."
    }

    private func activeVaultCard(_ vault: ProtectedVault) -> some View {
        let refresh = protectedVaultStore.refreshState(for: vault.id)
        let pendingTitle = vault.status == .fundingBroadcast ? vault.fundingAttempt.map { $0.acknowledged ? "Awaiting Confirmation" : "Funding Unconfirmed" } : nil
        let mature = ProtectedVaultMaturityPresentation.isMature(vault, info: refresh.lastSuccessfulInfo,
            network: preferences.network.title, nodeLabel: ProtectedVaultNodeLabel.make(preferences: preferences))
        let title = pendingTitle ?? refresh.statusTitle(lastKnown: vault.status == .active || mature ? "Active" : vault.status.title)
        let statusColor: Color = switch vault.status {
        case .active: .green
        case .pendingWithdrawal: mature ? .green : .red
        case .incompatibleFunding: .red
        case .fundingBroadcast, .localDraft: .orange
        case .spent: .green
        }
        return HStack(spacing: 12) {
            Label("Protected Vault", systemImage: "lock.shield")
                .labelStyle(.iconOnly)
                .font(.body)
                .imageScale(.large)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(vault.displayName)
                        .font(.headline)

                    Spacer()

                    HStack(spacing: 4) {
                        if vault.status == .spent && !refresh.isStale {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                        }
                        Text(title)
                            .font(.system(size: UIFont.preferredFont(forTextStyle: .caption1).pointSize * 1.05, weight: .semibold))
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    .foregroundStyle(title == "Unavailable" ? .orange : statusColor)
                    .frame(width: 132, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Text("\(KasAmountFormat.decimal(vault.lockedAmount ?? vault.amount)) \(preferences.network.currencySymbol)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                if refresh.isStale {
                    Label(refresh.lastSuccessfulInfo == nil ? "Status not verified · refresh needed" : "Refresh needed · showing last known status", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
                    "\(vault.displayName), \(title), \(KasAmountFormat.decimal(vault.lockedAmount ?? vault.amount)) \(preferences.network.currencySymbol)"
        )
    }

    private func openVault(_ route: WalletRoute, itemID: UUID, profileID: UUID) {
        navigationPath.append(route)
        Task { @MainActor in
            await Task.yield()
            protectedVaultStore.recordOpened(id: itemID, profileID: profileID)
        }
    }

    private func vaultNavigationLabel<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 12) {
            content()
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func setupDraftCard(_ draft: ProtectedVaultSetupDraft) -> some View {
        HStack(spacing: 12) {
            Label("Protected Vault", systemImage: "lock.shield")
                .labelStyle(.iconOnly)
                .font(.body)
                .imageScale(.large)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Protected Vault")
                        .font(.headline)
                    Spacer()
                    Text("Setup Draft")
                        .font(.system(size: UIFont.preferredFont(forTextStyle: .caption1).pointSize * 1.05, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                Text("Tap to resume setup")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Protected Vault, Setup Draft, tap to resume setup")
    }

    private func timeLockedSetupDraftCard(_ draft: TimeLockedVaultSetupDraft) -> some View {
        let funded = draft.fundingTransactionID != nil
        let spent = draft.claimTransactionID != nil
        let refresh = protectedVaultStore.refreshState(for: draft.id)
        let title = draft.fundingAttempt.map { $0.acknowledged ? "Awaiting Confirmation" : "Funding Unconfirmed" }
            ?? (funded ? refresh.statusTitle(lastKnown: spent ? "Spent" : "Active") : "Setup Draft")
        let balanceSompi = spent ? 0 : (draft.amountSompi ?? 0)
        let balanceText = "\(KasAmountFormat.transaction(balanceSompi)) \(preferences.network.currencySymbol)"
        return HStack(spacing: 12) {
            Label("Time Locked Vault", systemImage: "clock.badge.checkmark")
                .labelStyle(.iconOnly)
                .font(.body)
                .imageScale(.large)
                .foregroundStyle(.tint)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(draft.displayName)
                        .font(.headline)
                    Spacer()
                    HStack(spacing: 4) {
                        if spent && !refresh.isStale {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption.weight(.semibold))
                        }
                        Text(title)
                            .font(.system(size: UIFont.preferredFont(forTextStyle: .caption1).pointSize * 1.05, weight: .semibold))
                    }
                    .foregroundStyle(funded && draft.fundingAttempt == nil && title != "Unavailable" ? Color.green : Color.orange)
                }
                Text(funded ? balanceText : "Tap to resume setup")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                if refresh.isStale {
                    Label(refresh.lastSuccessfulInfo == nil ? "Status not verified · refresh needed" : "Refresh needed · showing last known status", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(draft.displayName), \(title), \(funded ? balanceText : "tap to resume setup")")
    }

    private var unavailableAccountView: some View {
        ContentUnavailableView(
            "Account Unavailable",
            systemImage: "wallet.pass",
            description: Text("Return to the Wallet screen and select an account.")
        )
    }

    private func walletHomeReceiveAddress(for profile: WalletProfile) -> String {
        guard !profile.receiveAddresses.isEmpty else {
            return "No receive address"
        }

        let index = walletStore.lastViewedReceiveIndex(
            for: profile.id,
            addressCount: profile.receiveAddresses.count
        )

        return profile.receiveAddresses[index]
    }

    private func copyWalletHomeReceiveAddress(for profile: WalletProfile) {
        guard !profile.receiveAddresses.isEmpty else { return }
        let address = walletHomeReceiveAddress(for: profile)
        PrivatePasteboard.copy(address)
        copyFeedbackCenter.showCopied(address)
    }

    private var balanceAmountText: String {
        guard let balance = syncService.snapshot?.balance.totalKas else { return "" }
        guard showingSecondaryCurrency && preferences.network == .mainnet else {
            return KasBalanceFormatter.string(
                from: balance,
                decimalPlaces: preferences.kasBalanceDecimalPlaces
            )
        }
        guard let converted = priceService.convertedBalance(
            kas: balance,
            currency: preferences.secondaryCurrency
        ) else {
            return "—"
        }

        switch preferences.secondaryCurrency {
        case .btc:
            return converted.formatted(.number.precision(.fractionLength(0...8)))
        case .usd:
            return converted.formatted(.number.precision(.fractionLength(2)))
        }
    }

    private var balanceUnitText: String {
        guard syncService.snapshot?.balance.totalKas != nil else { return "" }
        if preferences.network == .testnet10 { return "TKAS" }
        return showingSecondaryCurrency ? preferences.secondaryCurrency.rawValue.uppercased() : "KAS"
    }

    private var balanceDisplayText: String {
        guard !balanceAmountText.isEmpty else { return "" }
        return "\(balanceAmountText) \(balanceUnitText)"
    }

    private var balanceAccessibilityLabel: String {
        guard !balanceAmountText.isEmpty else { return "Balance unavailable" }
        return "\(balanceAmountText) \(balanceUnitText)"
    }

    private func refreshSelectedWallet(force: Bool) async {
        guard let profile = walletStore.selectedProfile else { return }
        if force {
            _ = await syncService.refreshBalance(profile: profile, walletStore: walletStore,
                engine: engine, preferences: preferences)
            return
        }
        guard syncService.snapshot == nil else { return }
        await syncService.refresh(
            .init(reason: .activation, work: profile.isTangemWallet ? [.wallet] : [.wallet, .transactionHistory]),
            profile: profile, walletStore: walletStore, engine: engine, preferences: preferences
        )
    }

    private func historicalCoverageMessage(for profile: WalletProfile) -> String? {
        if let error = syncService.historicalDiscoveryError { return error }
        if max(profile.nextReceiveIndex, profile.nextChangeIndex) >= 462 {
            return "This account is near the supported 512-address limit. A full 50-address buffer may no longer be available."
        }
        return nil
    }

    private func compactActionLabel(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 5)
    }

    private func relativeAge(from timestamp: TimeInterval, now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince1970 - timestamp))
        if elapsed < 60 { return "\(elapsed) sec ago" }
        let minutes = elapsed / 60
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        return "\(hours) hr ago"
    }
}

private struct ProtectedVaultSetupDraftResumeView: View {
    let draft: ProtectedVaultSetupDraft
    let profile: WalletProfile
    let onCreated: (ProtectedVault, [WalletUTXO], ProtectedVaultFundingFeeSelection) -> Void

    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @State private var restoredUTXOs: [WalletUTXO] = []
    @State private var needsUTXOReselection = false
    @State private var isValidating = true
    @State private var validationError: String?
    @State private var hasStartedInitialValidation = false

    var body: some View {
        Group {
            if isValidating {
                ProgressView("Revalidating saved funding UTXOs…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let validationError {
                ContentUnavailableView(
                    label: {
                        Label("Funding UTXOs Couldn’t Be Verified", systemImage: "square.stack.3d.up.slash")
                    },
                    description: {
                        Text(validationError)
                    },
                    actions: {
                        Button("Retry") { Task { await validateSavedUTXOs() } }
                            .buttonStyle(.borderedProminent)
                    }
                )
            } else {
                ProtectedVaultRulesView(
                    profile: profile,
                    setupDraft: draft,
                    restoredUTXOs: restoredUTXOs,
                    needsUTXOReselection: needsUTXOReselection,
                    onCreated: onCreated
                )
            }
        }
        .task {
            guard !hasStartedInitialValidation else { return }
            hasStartedInitialValidation = true
            await validateSavedUTXOs()
        }
    }

    @MainActor
    private func validateSavedUTXOs() async {
        isValidating = true
        validationError = nil
        await syncService.refresh(
            .init(reason: .transactionValidation, work: [.wallet]),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        guard case .connected = syncService.state,
              let currentUTXOs = syncService.snapshot?.utxos else {
            validationError = "Connect to the wallet network and retry before resuming this draft. Its saved inputs must be checked against current wallet UTXOs."
            isValidating = false
            return
        }

        let savedIDs = Set(draft.selectedUTXOIDs)
        restoredUTXOs = currentUTXOs.filter { savedIDs.contains($0.id) }
        needsUTXOReselection = restoredUTXOs.count != draft.selectedUTXOIDs.count
        isValidating = false
    }
}

private struct TimeLockedUTXORulesView: View {
    let profile: WalletProfile
    let setupDraft: TimeLockedVaultSetupDraft?
    let onFundingComplete: (UUID, UUID, String, String?) -> Void
    @State private var unlockDate: Date
    @State private var showingVaultFlowInfo = false
    @State private var showingUnlockDateInfo = false
    @State private var selectedUTXOs: [WalletUTXO]
    @State private var needsUTXOReselection: Bool
    @State private var showingDetails: Bool
    @State private var activeDraft: TimeLockedVaultSetupDraft?
    @State private var showingDraftExitPrompt = false
    @State private var draftSaveError: String?

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore

    init(
        profile: WalletProfile,
        setupDraft: TimeLockedVaultSetupDraft? = nil,
        restoredUTXOs: [WalletUTXO] = [],
        needsUTXOReselection: Bool = false,
        onFundingComplete: @escaping (UUID, UUID, String, String?) -> Void
    ) {
        self.profile = profile
        self.setupDraft = setupDraft
        self.onFundingComplete = onFundingComplete
        _unlockDate = State(initialValue: setupDraft?.unlockDate
            ?? Date.now.addingTimeInterval(5 * 60))
        _selectedUTXOs = State(initialValue: restoredUTXOs)
        _needsUTXOReselection = State(initialValue: needsUTXOReselection)
        _showingDetails = State(initialValue: setupDraft?.step == .fundingDetails && !needsUTXOReselection)
        _activeDraft = State(initialValue: setupDraft)
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 10) {
                    flowStep("Fund", symbol: "square.stack.3d.up")
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    flowStep("Locked", symbol: "lock.fill")
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    flowStep("Unlocks", symbol: "clock.badge.checkmark")
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    flowStep("Send", symbol: "arrow.up.right")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .listRowBackground(Color(.secondarySystemGroupedBackground))
            } header: {
                HStack(spacing: 6) {
                    Text("Vault Flow")
                    Button {
                        showingVaultFlowInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About the vault flow")
                }
            }

            Section {
                DatePicker("Date", selection: $unlockDate, in: Date.now..., displayedComponents: .date)
                DatePicker("Time", selection: $unlockDate, in: Date.now..., displayedComponents: .hourAndMinute)
            } header: {
                HStack(spacing: 6) {
                    Text("Unlock Date")
                    Button {
                        showingUnlockDateInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About the unlock date")
                }
            } footer: {
                Text("The date is an estimate. The vault will unlock at a DAA score set during review.")
            }

            Section {
                if needsUTXOReselection {
                    Text("One or more saved funding UTXOs are no longer available. Select the inputs again before continuing.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                NavigationLink {
                    SendUTXOSelectionView(
                        profile: profile,
                        transactionType: .standard,
                        clearSelectionOnAppear: true,
                        showingSendFlow: .constant(false),
                        protectedVaultSelection: { selectedUTXOs = $0 },
                        initialProtectedVaultUTXOs: selectedUTXOs,
                        selectionButtonTitle: "Select UTXOs"
                    )
                } label: {
                    HStack {
                        Text("Select UTXOs")
                        Spacer()
                        if !selectedUTXOs.isEmpty {
                            Text("\(selectedUTXOs.count) selected")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("Funding")
            } footer: {
                if !selectedUTXOs.isEmpty {
                    Text("Selected input total: \(KasAmountFormat.transaction(selectedInputTotal)) \(KaspaNetwork(rawValue: profile.network)?.currencySymbol ?? "KAS")")
                }
            }

            Section {
                Button {
                    let draft = makeDraft(step: .fundingDetails)
                    guard protectedVaultStore.saveTimeLockedSetupDraft(draft) else {
                        draftSaveError = protectedVaultStore.storageError
                            ?? "The time-locked vault draft could not be saved. Check device storage before continuing."
                        return
                    }
                    activeDraft = draft
                    needsUTXOReselection = false
                    showingDetails = true
                } label: {
                    Text("Continue")
                        .frame(maxWidth: .infinity)
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .controlSize(.large)
                .disabled(selectedUTXOs.isEmpty || unlockDate <= .now || selectedInputTotal == UInt64.max)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        .navigationTitle("Time-Lock Rules")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    if activeDraft == nil { dismiss() }
                    else { showingDraftExitPrompt = true }
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
            }
        }
        .navigationDestination(isPresented: detailsNavigation) {
            if let activeDraft {
                TimeLockedFundingDetailsView(
                    profile: profile,
                    selectedUTXOs: selectedUTXOs,
                    unlockDate: unlockDate,
                    setupDraft: activeDraft,
                    onFundingComplete: onFundingComplete
                )
            }
        }
        .alert("Leave Vault Setup?", isPresented: $showingDraftExitPrompt) {
            Button("Save as Draft") {
                let draft = makeDraft(step: .rules)
                if protectedVaultStore.saveTimeLockedSetupDraft(draft) {
                    activeDraft = draft
                    dismiss()
                } else {
                    draftSaveError = protectedVaultStore.storageError
                        ?? "The time-locked vault draft could not be saved."
                }
            }
            Button("Cancel Draft", role: .destructive) {
                if let activeDraft, !protectedVaultStore.removeTimeLockedSetupDraft(id: activeDraft.id) {
                    draftSaveError = protectedVaultStore.storageError ?? "This vault has funding activity and cannot be deleted as a draft."
                    return
                }
                dismiss()
            }
            Button("Keep Editing", role: .cancel) { }
        } message: {
            Text("Save your time-locked vault setup to continue later, or cancel and remove this draft.")
        }
        .alert("Draft Could Not Be Saved", isPresented: Binding(
            get: { draftSaveError != nil },
            set: { if !$0 { draftSaveError = nil } }
        )) {
            Button("OK", role: .cancel) { draftSaveError = nil }
        } message: {
            Text(draftSaveError ?? "")
        }
        .alert("Vault Flow", isPresented: $showingVaultFlowInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Fund: send KAS into the vault. Locked: the KAS cannot be sent before the unlock score. Unlocks: reaching that score makes a claim possible; nothing moves automatically. Send: sign and broadcast a claim to the destination fixed in the vault rules.")
        }
        .alert("Unlock Date", isPresented: $showingUnlockDateInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Choose when you want the KAS to become available. Before funding, the app will convert this date and time to a DAA score for the on-chain lock. The displayed date is an estimate; the DAA score controls when a claim can be accepted.")
        }
        .onChange(of: selectedUTXOs) { _, selected in
            if !selected.isEmpty { needsUTXOReselection = false }
        }
    }

    private func flowStep(_ title: String, symbol: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.accentColor)
            Text(title)
                .font(.caption.weight(.medium))
        }
        .frame(maxWidth: .infinity)
    }

    private var selectedInputTotal: UInt64 {
        selectedUTXOs.reduce(0) { total, utxo in
            let sum = total.addingReportingOverflow(utxo.amount)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }

    private func makeDraft(step: TimeLockedVaultSetupDraft.Step) -> TimeLockedVaultSetupDraft {
        let latestDraft = activeDraft.flatMap {
            protectedVaultStore.timeLockedSetupDraft(id: $0.id)
        } ?? activeDraft
        if let latestDraft, latestDraft.fundingTransactionID != nil {
            return latestDraft
        }
        let sameUnlockDate = latestDraft?.unlockDate == unlockDate
        return TimeLockedVaultSetupDraft(
            id: latestDraft?.id ?? UUID(),
            profileID: profile.id,
            createdAt: latestDraft?.createdAt ?? .now,
            unlockDate: unlockDate,
            selectedUTXOIDs: selectedUTXOs.map(\.id),
            destination: latestDraft?.destination ?? "",
            amountText: latestDraft?.amountText ?? "",
            changeAddressIndex: latestDraft?.changeAddressIndex,
            usesCustomFee: latestDraft?.usesCustomFee ?? false,
            customFeeText: latestDraft?.customFeeText ?? "",
            nonceHex: latestDraft?.nonceHex,
            locktimeDAA: sameUnlockDate ? latestDraft?.locktimeDAA : nil,
            ownerDerivationIndex: latestDraft?.ownerDerivationIndex,
            ownerPublicKey: latestDraft?.ownerPublicKey,
            redeemScriptHex: sameUnlockDate ? latestDraft?.redeemScriptHex : nil,
            vaultAddress: sameUnlockDate ? latestDraft?.vaultAddress : nil,
            amountSompi: latestDraft?.amountSompi,
            covenantID: latestDraft?.covenantID,
            fundingTransactionID: latestDraft?.fundingTransactionID,
            claimTransactionID: latestDraft?.claimTransactionID,
            step: step,
            scriptVersion: latestDraft?.effectiveScriptVersion ?? CovenantCreationPolicy.timeLockedScriptVersion
        )
    }

    private var detailsNavigation: Binding<Bool> {
        Binding(
            get: { showingDetails },
            set: { isPresented in
                showingDetails = isPresented
                guard !isPresented, activeDraft != nil else { return }
                let draft = makeDraft(step: .rules)
                if protectedVaultStore.saveTimeLockedSetupDraft(draft) {
                    activeDraft = draft
                } else {
                    draftSaveError = protectedVaultStore.storageError
                        ?? "The time-locked vault draft could not be saved."
                }
            }
        )
    }
}

private struct TimeLockedVaultSetupDraftResumeView: View {
    let draft: TimeLockedVaultSetupDraft
    let profile: WalletProfile
    var isArchived = false
    let onFundingComplete: (UUID, UUID, String, String?) -> Void

    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @State private var restoredUTXOs: [WalletUTXO] = []
    @State private var needsUTXOReselection = false
    @State private var isValidating = true
    @State private var validationError: String?

    var body: some View {
        Group {
            if draft.fundingTransactionID != nil {
                TimeLockedVaultStatusView(draft: draft, profile: profile, isArchived: isArchived)
            } else if isValidating {
                ProgressView("Revalidating saved funding UTXOs…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let validationError {
                ContentUnavailableView(
                    label: { Label("Funding UTXOs Couldn’t Be Verified", systemImage: "square.stack.3d.up.slash") },
                    description: { Text(validationError) },
                    actions: {
                        Button("Retry") { Task { await validateSavedUTXOs() } }
                            .buttonStyle(.borderedProminent)
                    }
                )
            } else {
                TimeLockedUTXORulesView(
                    profile: profile,
                    setupDraft: draft,
                    restoredUTXOs: restoredUTXOs,
                    needsUTXOReselection: needsUTXOReselection,
                    onFundingComplete: onFundingComplete
                )
            }
        }
        .task {
            if draft.fundingTransactionID == nil { await validateSavedUTXOs() }
        }
    }

    @MainActor
    private func validateSavedUTXOs() async {
        isValidating = true
        validationError = nil
        await syncService.refresh(
            .init(reason: .transactionValidation, work: [.wallet]),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        guard case .connected = syncService.state,
              let currentUTXOs = syncService.snapshot?.utxos else {
            validationError = "Connect to the wallet network and retry before resuming this draft. Its saved inputs must be checked against current wallet UTXOs."
            isValidating = false
            return
        }
        let savedIDs = Set(draft.selectedUTXOIDs)
        restoredUTXOs = currentUTXOs.filter { savedIDs.contains($0.id) }
        needsUTXOReselection = restoredUTXOs.count != draft.selectedUTXOIDs.count
        isValidating = false
    }
}

private struct VaultTransactionCard: View {
    let title: String
    let transactionID: String
    let transactionURL: URL

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.title3.weight(.semibold))
                Link(destination: transactionURL) {
                    Text(transactionID)
                        .font(.body.monospaced())
                        .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        .multilineTextAlignment(.leading)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier(AppAddressBubble())
                }
                .accessibilityLabel("Open \(title.lowercased()) transaction \(transactionID)")
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
            }
            .modifier(AppCardSurface())
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }
}

private struct TimeLockedVaultStatusView: View {
    let draft: TimeLockedVaultSetupDraft
    let profile: WalletProfile
    var isArchived = false

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var syncService: WalletSyncService
    @StateObject private var fundingRetry = VaultFundingRetryCoordinator()
    @State private var currentDAA: UInt64?
    @State private var vaultUTXO: WalletUTXO?
    @State private var feeSompi: UInt64?
    @State private var claimFeeOption: PreparedVaultTransaction?
    @State private var showingLowerFeeConfirmation = false
    @State private var lowerFeeProposal: PreparedVaultTransaction?
    @State private var isRefreshing = false
    @State private var isPreparingClaim = false
    @State private var isBroadcastingClaim = false
    @State private var showingClaimReview = false
    @State private var claimContext: VaultRefreshCoordinator.Context?
    @State private var hardwareClaimSession: VaultHardwareSigningSession?
    @State private var claimPSKB: String?
    @State private var claimSummary: PSKTSummary?
    @State private var claimReviewChecks: [ProtectedVaultSecurityCheck] = []
    @State private var claimTransactionID: String?
    @State private var claimRecordSaveFailed = false
    @State private var showingBroadcastSuccess = false
    @State private var errorMessage: String?
    @State private var showingArchiveConfirmation = false
    @State private var showingRenamePrompt = false
    @State private var renameText = ""

    private var savedDraft: TimeLockedVaultSetupDraft {
        protectedVaultStore.timeLockedSetupDraft(id: draft.id) ?? draft
    }

    private var descriptor: TimeLockedDestinationDescriptor? {
        guard let ownerDerivationIndex = savedDraft.ownerDerivationIndex,
              let ownerPublicKey = savedDraft.ownerPublicKey,
              let locktimeDAA = savedDraft.locktimeDAA,
              let nonceHex = savedDraft.nonceHex,
              let redeemScriptHex = savedDraft.redeemScriptHex,
              let vaultAddress = savedDraft.vaultAddress else { return nil }
        return TimeLockedDestinationDescriptor(
            ownerDerivationIndex: ownerDerivationIndex,
            ownerPublicKey: ownerPublicKey,
            destinationAddress: savedDraft.destination,
            locktimeDAA: locktimeDAA,
            maximumClaimFeeSompi: CovenantCreationPolicy.maximumFee(version: savedDraft.effectiveScriptVersion, timeLocked: true),
            nonceHex: nonceHex,
            redeemScriptHex: redeemScriptHex,
            vaultAddress: vaultAddress,
            scriptVersion: savedDraft.scriptVersion
        )
    }

    private var isUnlocked: Bool {
        guard savedDraft.claimTransactionID == nil else { return false }
        guard let currentDAA, let locktimeDAA = savedDraft.locktimeDAA else { return false }
        return CovenantDAAMaturity.timeLockIsSpendable(currentDAA: currentDAA, locktimeDAA: locktimeDAA)
    }

    private var statusLabel: String {
        if protectedVaultStore.postBroadcastVerificationTokens[draft.id] != nil { return "Verifying Broadcast…" }
        if savedDraft.claimIsAwaitingAcceptance { return "Broadcast Unconfirmed" }
        let state = protectedVaultStore.refreshState(for: savedDraft.id)
        if savedDraft.claimTransactionID != nil { return state.statusTitle(lastKnown: "Spent") }
        if vaultUTXO != nil, let currentDAA, let locktime = savedDraft.locktimeDAA {
            return CovenantDAAMaturity.timeLockIsSpendable(currentDAA: currentDAA, locktimeDAA: locktime) ? "Spendable" : "Locked"
        }
        if let attempt = savedDraft.fundingAttempt { return attempt.acknowledged ? "Awaiting Confirmation" : "Funding Unconfirmed" }
        if let locktime = savedDraft.locktimeDAA,
           let score = state.lastSuccessfulInfo?.currentDAAScore {
            let cached = CovenantDAAMaturity.timeLockIsSpendable(currentDAA: score, locktimeDAA: locktime) ? "Spendable" : "Locked"
            return state.statusTitle(lastKnown: cached)
        }
        if state.lastSuccessfulInfo != nil { return "Funded" }
        return isRefreshing ? "Checking" : "Unavailable"
    }

    private var statusColor: Color {
        switch statusLabel {
        case "Locked": .red
        case "Spendable", "Spent": .green
        default: .secondary
        }
    }

    private var statusSymbol: String {
        switch statusLabel {
        case "Locked": "lock.fill"
        case "Spendable", "Spent": "checkmark.circle.fill"
        case "Checking": "arrow.clockwise"
        default: "questionmark.circle"
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 6) {
                        Image(systemName: statusSymbol)
                        Text(statusLabel)
                    }
                    .fixedSize()
                    .foregroundStyle(statusColor)
                } label: {
                    Text("Status")
                }
                LabeledContent(
                    "Balance",
                    value: formatKas(vaultUTXO?.amount ?? (savedDraft.claimTransactionID == nil ? (savedDraft.amountSompi ?? 0) : 0))
                )
                LabeledContent(
                    "Unlock Date",
                    value: savedDraft.unlockDate.formatted(date: .abbreviated, time: .shortened)
                )
                if let locktimeDAA = savedDraft.locktimeDAA {
                    LabeledContent("Unlock DAA", value: locktimeDAA.formatted())
                }
                LabeledContent("Current DAA", value: currentDAA?.formatted() ?? "—")
                LabeledContent(
                    "Created",
                    value: savedDraft.createdAt.formatted(date: .abbreviated, time: .shortened)
                )
            } header: {
                vaultSummaryHeader(isArchived: isArchived || savedDraft.archivedAt != nil)
            }

            if let descriptor {
                Section {
                    SendReviewAddressCard(
                        title: "Destination", address: descriptor.destinationAddress,
                        accessibilityLabel: "Copy destination address"
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                Section {
                    SendReviewAddressCard(
                        title: "Vault Address", address: descriptor.vaultAddress,
                        accessibilityLabel: "Copy vault address",
                        amountText: savedDraft.amountSompi.map(formatKas)
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            if let fundingTransactionID = savedDraft.fundingTransactionID {
                VaultTransactionCard(
                    title: "Vault Funding Transaction",
                    transactionID: fundingTransactionID,
                    transactionURL: preferences.explorer.transactionURL(
                        fundingTransactionID,
                        network: preferences.network
                    )
                )
                .padding(.top, -6)
            }

            if let claimTransactionID = savedDraft.claimTransactionID {
                VaultTransactionCard(
                    title: "Vault Spend Transaction",
                    transactionID: claimTransactionID,
                    transactionURL: preferences.explorer.transactionURL(
                        claimTransactionID,
                        network: preferences.network
                    )
                )
                .padding(.top, -6)
            }

            ForEach((savedDraft.spendReceipts ?? []).filter { $0.invalidatedAt != nil && $0.transactionID != savedDraft.claimTransactionID }) { receipt in
                VaultTransactionCard(title: receipt.isReverted ? "Reverted Vault Spend" : "Unconfirmed Vault Spend", transactionID: receipt.transactionID,
                    transactionURL: preferences.explorer.transactionURL(receipt.transactionID, network: preferences.network))
                    .padding(.top, -6)
            }

            if (protectedVaultStore.postBroadcastVerificationTokens[draft.id] == nil || claimRecordSaveFailed),
               let errorMessage = errorMessage ?? protectedVaultStore.refreshState(for: savedDraft.id).errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
            if protectedVaultStore.postBroadcastVerificationTokens[draft.id] != nil {
                Section { ProgressView("Verifying broadcast…") }
            } else if isRefreshing {
                Section {
                    ProgressView("Checking \(preferences.network.title)…")
                }
            }
        }
        .listSectionSpacing(12)
        .navigationTitle("Vault Status")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if savedDraft.claimTransactionID == nil {
                Button {
                    Task { await prepareClaim() }
                } label: {
                    if isPreparingClaim || isBroadcastingClaim {
                        ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                    } else {
                        Text("Spend from Vault")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!CovenantNetworkPolicy.supports(preferences.network) || !isUnlocked || vaultUTXO == nil || feeSompi == nil
                    || (vaultUTXO == nil && protectedVaultStore.refreshState(for: savedDraft.id).isStale)
                    || isRefreshing || isPreparingClaim || isBroadcastingClaim)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if protectedVaultStore.fundingAttempt(id: savedDraft.id, type: .timeLocked) != nil {
                        Button("Retry Funding", systemImage: "arrow.clockwise") {
                            Task { await retryFunding() }
                        }
                        .disabled(fundingRetry.isWorking || isRefreshing)
                    }
                    Button("Rename Vault", systemImage: "pin") {
                        renameText = savedDraft.displayName
                        showingRenamePrompt = true
                    }
                    if isArchived || savedDraft.archivedAt != nil {
                        Button {
                            if protectedVaultStore.setArchived(false, for: savedDraft.id, type: .timeLocked) {
                                dismiss()
                            }
                        } label: {
                            Label("Restore Vault", systemImage: "arrow.uturn.backward")
                        }
                    } else {
                        Button {
                            showingArchiveConfirmation = true
                        } label: {
                            Label("Archive Vault", systemImage: "archivebox")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Vault Options")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await refresh() }
                }
                .disabled(isRefreshing)
            }
        }
        .confirmationDialog(
            "Archive this vault?",
            isPresented: $showingArchiveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Archive Vault") {
                if protectedVaultStore.setArchived(true, for: savedDraft.id, type: .timeLocked) {
                    dismiss()
                }
            }
        } message: {
            Text("Archiving hides this vault from Active Vaults. Its saved details remain available in Archived, and no on-chain funds are moved or recovered.")
        }
        .modifier(VaultFundingRetryAlert(coordinator: fundingRetry, retry: {
            Task { await retryFunding() }
        }))
        .alert("Rename Vault", isPresented: $showingRenamePrompt) {
            TextField("Vault name", text: $renameText)
                .textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                protectedVaultStore.renameTimeLockedVault(id: savedDraft.id, to: renameText)
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Choose a name for this vault.")
        }
        .alert("Lower Network Fee", isPresented: $showingLowerFeeConfirmation) {
            Button("Cancel", role: .cancel) { lowerFeeProposal = nil }
            Button("Use Lower Fee") {
                let approved = lowerFeeProposal?.pskb
                lowerFeeProposal = nil
                Task { await prepareClaim(approvedLowerFeePSKB: approved) }
            }
        } message: {
            Text("The normal fee target is unavailable. Use \(formatKas(lowerFeeProposal?.feeSompi ?? 0)) instead? Confirmation may be delayed.")
        }
        .navigationDestination(isPresented: $showingClaimReview) {
            if let session = hardwareClaimSession {
                TimeLockedClaimReviewView(
                    session: session,
                    checks: claimReviewChecks,
                    permitsLocalSigning: CovenantNetworkPolicy.permitsLocalSigning(preferences.network)
                        && profile.isLocalTestnetWallet,
                    onLocalBroadcast: { await signAndBroadcastClaim(); return errorMessage },
                    onBroadcast: { signed in try await broadcastClaim(signedPSKB: signed) },
                    onReviewChecks: { signed in try await verifySignedClaimReview(signed) },
                    onComplete: { showingClaimReview = false }
                )
            }
        }
        .fullScreenCover(isPresented: $showingBroadcastSuccess) {
            if let claimTransactionID {
                BroadcastSuccessView(transactionID: claimTransactionID) {
                    showingBroadcastSuccess = false
                }
            }
        }
        .task {
            if savedDraft.claimIsAwaitingAcceptance {
                if protectedVaultStore.postBroadcastVerificationTokens[draft.id] == nil {
                    let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
                    let token = protectedVaultStore.beginPostBroadcastVerification(id: draft.id)
                    await protectedVaultStore.verifyAfterBroadcast(id: draft.id, token: token, type: .timeLocked,
                        context: context, engine: engine, preferences: preferences,
                        isCurrentAccount: { walletStore.selectedProfileID == profile.id })
                }
            } else { await refresh() }
        }
        .refreshable { await refresh() }
        .onChange(of: protectedVaultStore.refreshState(for: draft.id).lastSuccessfulInfo) { _, info in
            guard info != nil, !protectedVaultStore.refreshState(for: draft.id).isStale else { return }
            if !claimRecordSaveFailed { errorMessage = nil }
            if savedDraft.claimTransactionID != nil {
                vaultUTXO = nil; feeSompi = nil; claimFeeOption = nil
            }
        }
    }

    @MainActor private func retryFunding() async {
        await retrySavedVaultFunding(id: savedDraft.id, profileID: savedDraft.profileID, type: .timeLocked,
            coordinator: fundingRetry, store: protectedVaultStore, engine: engine, preferences: preferences,
            walletStore: walletStore, appLock: appLockService, syncService: syncService,
            refresh: { await refresh() })
    }

    @MainActor
    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        currentDAA = nil
        vaultUTXO = nil
        feeSompi = nil
        claimFeeOption = nil
        errorMessage = nil
        defer { isRefreshing = false }
        guard profile.network == preferences.network.rawValue,
              let descriptor else {
            errorMessage = "The vault account must match the selected network and its saved rules must be complete."
            return
        }
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        var phase = VaultRefreshFailure.Phase.status
        do {
            async let estimate = try? engine.getFeeEstimate(nodeConfiguration: preferences.nodeConfiguration)
            let outputs = try await protectedVaultStore.refreshTimeLockedOnChain(
                id: savedDraft.id, engine: engine, preferences: preferences)
            let feeEstimate = await estimate
            phase = .output
            let script = try await engine.vaultLiveOutputScript(redeem: descriptor.redeemScriptHex,
                address: descriptor.vaultAddress, network: preferences.network)
            let selected = try VaultLiveOutputVerifier.timeLocked(outputs, draft: savedDraft, script: script)
            try Task.checkCancellation()
            guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { return }
            let currentScore = protectedVaultStore.refreshState(for: savedDraft.id).lastSuccessfulInfo?.currentDAAScore
            currentDAA = currentScore
            vaultUTXO = selected
            claimFeeOption = nil
            feeSompi = nil
            if let utxo = vaultUTXO {
                phase = .fee
                let prepared = try await engine.prepareVaultTransactionWithFeeOption(
                    rate: feeEstimate?.normalSompiPerGram, maximumFee: descriptor.maximumClaimFeeSompi
                ) { fee in
                    try await engine.buildTimeLockedClaimPSKB(utxo: utxo, descriptor: descriptor, feeSompi: fee)
                }
                try Task.checkCancellation()
                guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else {
                    currentDAA = nil; vaultUTXO = nil
                    return
                }
                claimFeeOption = prepared
                feeSompi = prepared.feeSompi
            }
            if feeSompi == nil && savedDraft.claimTransactionID == nil {
                errorMessage = "No verified unspent vault output is available for a claim. Refresh the vault status."
            }
        } catch {
            guard !Task.isCancelled,
                  context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { return }
            errorMessage = VaultRefreshFailure.message(error, phase: phase, storageError: protectedVaultStore.storageError)
        }
    }

    @MainActor
    private func prepareClaim(approvedLowerFeePSKB: String? = nil) async {
        guard !isPreparingClaim else { return }
        isPreparingClaim = true
        errorMessage = nil
        claimPSKB = nil
        claimReviewChecks = []
        hardwareClaimSession = nil
        claimContext = nil
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        defer { isPreparingClaim = false }
        await refresh()
        guard isUnlocked, let descriptor, let utxo = vaultUTXO, let feeSompi else {
            errorMessage = "The vault is not yet unlocked, or its funded UTXO and fee could not be verified."
            return
        }
        do {
            guard let prepared = claimFeeOption else { throw KasSignerEngine.EngineError.invalidResponse }
            if prepared.requiresLowerFeeConfirmation && prepared.pskb != approvedLowerFeePSKB {
                lowerFeeProposal = prepared
                showingLowerFeeConfirmation = true
                return
            }
            let pskb = prepared.pskb
            _ = try await engine.vaultTransactionPolicy(pskb)
            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)
            guard summary.transactionVersion == 1,
                  summary.lockTime == descriptor.locktimeDAA,
                  summary.inputCount == 1, summary.outputCount == 1,
                  summary.totalInputSompi == utxo.amount,
                  summary.totalOutputSompi == utxo.amount - feeSompi,
                  summary.feeSompi == feeSompi,
                  summary.inputs?.first?.txID?.caseInsensitiveCompare(utxo.txID) == .orderedSame,
                  summary.inputs?.first?.index == utxo.index,
                  summary.inputs?.first?.sequence != UInt64.max,
                  summary.inputs?.first?.redeemScriptHex?.caseInsensitiveCompare(descriptor.redeemScriptHex) == .orderedSame,
                  summary.outputs?.first?.address?.caseInsensitiveCompare(descriptor.destinationAddress) == .orderedSame,
                  summary.outputs?.first?.amountSompi == utxo.amount - feeSompi,
                  summary.outputs?.first?.covenantID == nil else {
                errorMessage = "The claim transaction does not match this vault's saved rules."
                return
            }
            let session = try await VaultHardwareSigningSession.prepare(
                originalPSKB: pskb, ownerProfileID: profile.id, signingKpub: profile.kpub,
                chain: 0, index: descriptor.ownerDerivationIndex, network: preferences.network, engine: engine)
            try CovenantNetworkPolicy.requireCurrentReview(context,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            claimPSKB = pskb
            claimSummary = summary
            claimContext = context
            claimReviewChecks = try await verifyClaimReview(pskb, requiresSignature: false)
            hardwareClaimSession = session
            showingClaimReview = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func signAndBroadcastClaim() async {
        guard !isBroadcastingClaim else { return }
        isBroadcastingClaim = true
        errorMessage = nil
        defer { isBroadcastingClaim = false }
        guard await appLockService.authorizeTransactionBroadcast() else {
            errorMessage = appLockService.authenticationError.map { "Authentication failed: \($0)" }
                ?? "Authentication is required to claim the vault."
            return
        }
        do {
            _ = try await broadcastClaim(signedPSKB: nil)
            showingClaimReview = false
            showingBroadcastSuccess = true
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor
    private func verifySignedClaimReview(_ signed: String) async throws -> [ProtectedVaultSecurityCheck] {
        try await verifyClaimReview(signed, requiresSignature: true)
    }

    @MainActor
    private func verifyClaimReview(_ signed: String, requiresSignature: Bool) async throws -> [ProtectedVaultSecurityCheck] {
        guard let unsigned = claimSummary, let descriptor, let context = claimContext,
              profile.network == preferences.network.rawValue else {
            throw KasSignerEngine.EngineError.javascript("The claim changed. Prepare it again.")
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        let network = preferences.network
        let node = preferences.nodeConfiguration
        let summary = try await engine.summarizePSKB(signed, network: network)
        if requiresSignature { try SignedProtectedVaultFundingVerifier.verify(unsigned: unsigned, signed: summary) }
        else { try SignedProtectedVaultFundingVerifier.verifyTransactionContents(unsigned: unsigned, signed: summary) }
        let derived = try await engine.deriveTimeLockedDestination(
            profile: profile, receiveIndex: Int(descriptor.ownerDerivationIndex),
            destination: savedDraft.destination, locktimeDAA: descriptor.locktimeDAA,
            nonceHex: descriptor.nonceHex, scriptVersion: descriptor.effectiveScriptVersion)
        guard derived.redeemScriptHex.caseInsensitiveCompare(descriptor.redeemScriptHex) == .orderedSame,
              derived.vaultAddress.caseInsensitiveCompare(descriptor.vaultAddress) == .orderedSame,
              derived.ownerPublicKey.caseInsensitiveCompare(descriptor.ownerPublicKey) == .orderedSame,
              summary.lockTime == derived.locktimeDAA,
              summary.outputs?.first?.address?.caseInsensitiveCompare(derived.destinationAddress) == .orderedSame else {
            throw KasSignerEngine.EngineError.javascript("The signed destination or time lock does not match the saved vault rules.")
        }
        if requiresSignature { try await engine.verifyProtectedVaultApprovedSignature(signed) }
        _ = try await engine.vaultTransactionPolicy(signed)
        async let score = engine.getTestnet10DAAScore(nodeConfiguration: node)
        async let live = engine.syncAddress(descriptor.vaultAddress, nodeConfiguration: node)
        let (currentDAA, outputs) = try await (score, live)
        let script = try await engine.vaultLiveOutputScript(redeem: derived.redeemScriptHex,
            address: derived.vaultAddress, network: network)
        guard let verified = try VaultLiveOutputVerifier.timeLocked(outputs.utxos, draft: savedDraft, script: script),
              let input = summary.inputs?.first,
              verified.txID.caseInsensitiveCompare(input.txID ?? "") == .orderedSame,
              verified.index == input.index, summary.totalInputSompi == verified.amount else {
            throw KasSignerEngine.EngineError.javascript("The vault output changed. Prepare the claim again.")
        }
        guard CovenantDAAMaturity.timeLockIsSpendable(currentDAA: currentDAA, locktimeDAA: derived.locktimeDAA) else {
            throw KasSignerEngine.EngineError.javascript("The time lock has not matured. Refresh and try again.")
        }
        try Task.checkCancellation()
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        // Returned only after every cryptographic, policy and live-node check succeeds.
        return [
            .init(title: "Transaction matches reviewed amounts and fee", passed: true),
            .init(title: "Destination matches saved vault rules", passed: true),
            .init(title: requiresSignature ? "Owner signature verified" : "Covenant matches saved vault rules", passed: true),
            .init(title: "Vault input is verified and unspent", passed: true),
            .init(title: "Time lock has matured", passed: true),
            .init(title: "Covenant and fee policy verified", passed: true)
        ]
    }

    @MainActor
    private func broadcastClaim(signedPSKB: String?) async throws -> String {
        guard profile.network == preferences.network.rawValue,
              CovenantNetworkPolicy.supports(preferences.network), let claimPSKB, let claimSummary,
              let descriptor, let context = claimContext else {
            throw KasSignerEngine.EngineError.javascript("The claim changed. Prepare it again.")
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        let nodeConfiguration = preferences.nodeConfiguration
        let score = try await engine.getTestnet10DAAScore(nodeConfiguration: nodeConfiguration)
        guard CovenantDAAMaturity.timeLockIsSpendable(currentDAA: score, locktimeDAA: descriptor.locktimeDAA) else {
            throw KasSignerEngine.EngineError.javascript("The time lock has not matured. Refresh and try again.")
        }
        let latest = try await engine.syncAddress(descriptor.vaultAddress,
            nodeConfiguration: nodeConfiguration)
        let liveScript = try await engine.vaultLiveOutputScript(redeem: descriptor.redeemScriptHex,
            address: descriptor.vaultAddress, network: preferences.network)
        guard let verified = try VaultLiveOutputVerifier.timeLocked(latest.utxos, draft: savedDraft, script: liveScript),
              let input = claimSummary.inputs?.first,
              verified.txID.caseInsensitiveCompare(input.txID ?? "") == .orderedSame && verified.index == input.index else {
            throw KasSignerEngine.EngineError.javascript("The vault output changed. Prepare the claim again.")
        }
        let signed: String
        if let signedPSKB {
            signed = signedPSKB
        } else {
            guard CovenantNetworkPolicy.permitsLocalSigning(preferences.network), profile.isLocalTestnetWallet else {
                throw KasSignerEngine.EngineError.javascript("Sign this transaction with M5.")
            }
            let mnemonic = try TestnetSeedStore.load(for: profile.id)
            signed = try await engine.signTestnet10TimeLockedClaimPSKB(
                claimPSKB, mnemonic: mnemonic, receiveIndex: descriptor.ownerDerivationIndex)
        }
        let signedSummary = try await engine.summarizePSKB(signed, network: preferences.network)
        try SignedProtectedVaultFundingVerifier.verify(unsigned: claimSummary, signed: signedSummary)
        try await engine.verifyProtectedVaultApprovedSignature(signed)
        _ = try await engine.vaultTransactionPolicy(signed)
        try await protectedVaultStore.rememberSignedVaultTransaction(signed, profileID: profile.id, engine: engine)
        guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        let txid = try await engine.broadcastSignedPSKB(
            signed, nodeConfiguration: nodeConfiguration
        )
        claimTransactionID = txid
        vaultUTXO = nil; feeSompi = nil; claimFeeOption = nil
        let vaultSaved = protectedVaultStore.recordTimeLockedClaim(id: draft.id, transactionID: txid,
            fundingOutputIndex: verified.index)
        let walletSaved = walletStore.recordBroadcastedTransaction(
            profileID: profile.id, transactionID: txid,
            destination: descriptor.destinationAddress,
            amountSompi: (claimSummary.totalOutputSompi ?? 0),
            feeSompi: claimSummary.feeSompi ?? 0
        )
        claimRecordSaveFailed = !vaultSaved || !walletSaved
        if claimRecordSaveFailed {
            errorMessage = "Claim was broadcast, but its local record could not be fully saved. Keep transaction ID \(txid)."
        }
        if vaultSaved {
            let token = protectedVaultStore.beginPostBroadcastVerification(id: draft.id)
            Task {
                await syncService.refreshAfterBroadcast(profileID: profile.id, walletStore: walletStore,
                    protectedVaultStore: protectedVaultStore, engine: engine, preferences: preferences)
                await protectedVaultStore.verifyAfterBroadcast(id: draft.id, token: token, type: .timeLocked,
                    context: context, engine: engine, preferences: preferences,
                    isCurrentAccount: { walletStore.selectedProfileID == profile.id })
            }
        }
        return txid
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }
}

private struct TimeLockedClaimReviewView: View {
    let session: VaultHardwareSigningSession
    let checks: [ProtectedVaultSecurityCheck]
    let permitsLocalSigning: Bool
    let onLocalBroadcast: () async -> String?
    let onBroadcast: (String) async throws -> String
    let onReviewChecks: (String) async throws -> [ProtectedVaultSecurityCheck]
    let onComplete: () -> Void
    @State private var showingSigning = false
    @State private var isSigningLocally = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VerifiedTransactionSummaryCards(review: session.review)
                ProtectedVaultSecurityChecksCard(checks: checks)
                if !permitsLocalSigning {
                    Button("Sign Transaction") { showingSigning = true }
                        .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                        .disabled(isSigningLocally || checks.isEmpty || !checks.allSatisfy { $0.passed == true })
                }
                if permitsLocalSigning {
                    Button {
                        Task {
                            isSigningLocally = true
                            errorMessage = await onLocalBroadcast()
                            isSigningLocally = false
                        }
                    } label: {
                        if isSigningLocally { ProgressView() }
                        else { BroadcastTransactionLabel() }
                    }
                    .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                    .disabled(isSigningLocally || checks.isEmpty || !checks.allSatisfy { $0.passed == true })
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Review Transaction")
        .navigationBarBackButtonHidden(isSigningLocally)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(isPresented: $showingSigning) {
            VerifiedSigningPreparationView(
                review: session.review, protectedVaultMode: true,
                protectedVaultApprovedSpend: true, vaultSigningNetwork: session.network,
                onVaultBroadcast: onBroadcast,
                onVaultReviewChecks: onReviewChecks,
                onComplete: {
                    showingSigning = false
                    onComplete()
                }
            )
        }
    }
}

private struct VaultFundingAmountCard: View {
    @Binding var amountText: String
    @Binding var sendMax: Bool
    let selectedInputTotal: UInt64
    let feeSompi: UInt64?
    let changeSompi: UInt64?
    var minimumAmountSompi: UInt64 = 0
    @EnvironmentObject private var preferences: AppPreferences
    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)
    private func formatKas(_ value: UInt64) -> String { KasAmountFormat.transaction(value) + " " + preferences.network.currencySymbol }
    private func plainKas(_ value: UInt64) -> String { KasAmountFormat.input(value) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Amount").font(.headline)
                Text("Available balance: \(formatKas(selectedInputTotal))")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            HStack(spacing: 10) {
                TextField("0", text: $amountText)
                    .keyboardType(.decimalPad)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .disabled(sendMax)
                Text(preferences.network.currencySymbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            Toggle("Send Max", isOn: $sendMax)
                .font(.subheadline.weight(.semibold))
                .tint(accentColor)
                .disabled(feeSompi == nil)
                .onChange(of: sendMax) { _, enabled in
                    if enabled, let feeSompi, selectedInputTotal > feeSompi {
                        amountText = plainKas(selectedInputTotal - feeSompi)
                    }
                }
            if let amount = KasAmountFormat.parse(amountText), amount > 0, amount < minimumAmountSompi {
                Text("Minimum deposit: \(formatKas(minimumAmountSompi))")
                    .font(.caption).foregroundStyle(.red)
            } else if !amountText.isEmpty && changeSompi == nil {
                Text("Amount plus fee must fit within the selected input total.")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        .sendStyleCard()
    }
}

private struct VaultFundingChangeCard: View {
    let profile: WalletProfile
    let changeIndex: Int
    let sendMax: Bool
    @Binding var showingChangePicker: Bool
    var body: some View {
        Button {
            showingChangePicker = true
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Change Address").font(.headline).foregroundStyle(.primary)
                    Text(profile.changeAddresses.indices.contains(changeIndex)
                         ? profile.changeAddresses[changeIndex] : "No change address available")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(sendMax || profile.changeAddresses.isEmpty)
    }
}

private struct VaultFundingFeeCard: View {
    @Binding var usesCustomFee: Bool
    @Binding var customFeeText: String
    let feeSompi: UInt64?
    let feeError: String?
    @EnvironmentObject private var preferences: AppPreferences
    private func formatKas(_ value: UInt64) -> String { KasAmountFormat.transaction(value) + " " + preferences.network.currencySymbol }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fee").font(.headline)
            Picker("Fee", selection: $usesCustomFee) {
                Text("Normal").tag(false)
                Text("Custom").tag(true)
            }
            .pickerStyle(.segmented)
            if usesCustomFee {
                HStack(spacing: 10) {
                    TextField("0", text: $customFeeText)
                        .keyboardType(.decimalPad)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    Text(preferences.network.currencySymbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            if let feeError {
                Text(feeError).font(.caption).foregroundStyle(.secondary)
            }
            if let feeSompi {
                HStack {
                    Text(usesCustomFee ? "Selected fee" : "Estimated fee")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(formatKas(feeSompi))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                .font(.footnote)
            }
        }
        .sendStyleCard()
    }
}

private struct TimeLockedFundingDetailsView: View {
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]
    let unlockDate: Date
    let setupDraft: TimeLockedVaultSetupDraft
    let onFundingComplete: (UUID, UUID, String, String?) -> Void

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var syncService: WalletSyncService
    @State private var destination: String
    @State private var destinationValidationState = SetupDraftAddressValidationState()
    private var destinationValidation: AddressValidationResult? { destinationValidationState.result }
    private var isValidatingDestination: Bool { destinationValidationState.isValidating }
    @State private var amountText: String
    @State private var feeEstimate: FeeEstimate?
    @State private var feeError: String?
    @State private var reviewDescriptor: TimeLockedDestinationDescriptor?
    @State private var reviewFundingPlan: ProtectedVaultFundingPlan?
    @State private var isPreparingReview = false
    @State private var reviewError: String?
    @State private var showingReview = false
    @State private var showingScanner = false
    @State private var sendMax = false
    @State private var showingChangePicker = false
    @State private var selectedChangeIndex: Int?
    @State private var usesCustomFee: Bool
    @State private var customFeeText: String

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    init(
        profile: WalletProfile,
        selectedUTXOs: [WalletUTXO],
        unlockDate: Date,
        setupDraft: TimeLockedVaultSetupDraft,
        onFundingComplete: @escaping (UUID, UUID, String, String?) -> Void
    ) {
        self.profile = profile
        self.selectedUTXOs = selectedUTXOs
        self.unlockDate = unlockDate
        self.setupDraft = setupDraft
        self.onFundingComplete = onFundingComplete
        _destination = State(initialValue: setupDraft.destination)
        _amountText = State(initialValue: setupDraft.amountText)
        _selectedChangeIndex = State(initialValue: setupDraft.changeAddressIndex)
        _usesCustomFee = State(initialValue: setupDraft.usesCustomFee)
        _customFeeText = State(initialValue: setupDraft.customFeeText)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    destinationCard
                    amountCard
                    changeCard
                    feeCard
                    if let reviewError {
                        Label(reviewError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))

            Button {
                Task { await prepareReview() }
            } label: {
                if isPreparingReview {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 12)
                } else {
                    Text("Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isPreparingReview || !canAttemptReview)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("Destination & Amount")
                        .font(.headline)
                    Text("Time Locked Vault")
                        .font(.caption)
                        .fontWeight(.regular)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .sheet(isPresented: $showingScanner) {
            QRScannerView { scanned in
                destination = normalizedDestination(scanned)
                showingScanner = false
            }
        }
        .sheet(isPresented: $showingChangePicker) {
            CovenantChangeAddressPickerView(profile: profile, selectedIndex: $selectedChangeIndex)
        }
        .navigationDestination(isPresented: $showingReview) {
            if let reviewDescriptor, let plan = reviewFundingPlan {
                TimeLockedRuleReviewView(
                    profile: profile,
                    draftID: setupDraft.id,
                    selectedUTXOs: selectedUTXOs,
                    unlockDate: unlockDate,
                    descriptor: reviewDescriptor,
                    amountSompi: plan.depositSompi,
                    feeSompi: plan.feeSompi,
                    usesCustomFee: usesCustomFee,
                    changeSompi: plan.changeSompi,
                    changeIndex: changeIndex,
                    changeAddress: profile.changeAddresses.indices.contains(changeIndex)
                        ? profile.changeAddresses[changeIndex] : nil,
                    onFundingComplete: onFundingComplete
                )
            }
        }
        .onChange(of: destination) { _, _ in persistDraft() }
        .onChange(of: amountText) { _, _ in persistDraft() }
        .onChange(of: selectedChangeIndex) { _, _ in persistDraft() }
        .onChange(of: usesCustomFee) { _, _ in persistDraft() }
        .onChange(of: customFeeText) { _, _ in persistDraft() }
        .onChange(of: feeSompi) { _, fee in
            if sendMax, let fee, selectedInputTotal > fee {
                amountText = plainKas(selectedInputTotal - fee)
            }
        }
        .modifier(SetupDraftAddressRevalidation(address: $destination, state: $destinationValidationState,
            network: preferences.network.rawValue))
        .task { await refreshFee() }
    }

    private var destinationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Destination").font(.headline)
                Spacer()
                if isValidatingDestination {
                    ProgressView().controlSize(.small)
                } else if !destination.isEmpty, destinationValidation != nil {
                    Image(systemName: destinationIsValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(destinationIsValid ? accentColor : .red)
                }
            }
            TextField("\(preferences.network.addressPrefix)...", text: $destination, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.subheadline, design: .monospaced))
                .lineLimit(2...4)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(destination.isEmpty || destinationValidation == nil || isValidatingDestination ? Color.primary.opacity(0.06) : destinationIsValid ? accentColor.opacity(0.75) : Color.red.opacity(0.65), lineWidth: 1)
                }
            HStack(spacing: 10) {
                Button {
                    destination = normalizedDestination(UIPasteboard.general.string ?? "")
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity).frame(height: 22)
                }
                .buttonStyle(.bordered)
                Button {
                    showingScanner = true
                } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity).frame(height: 22)
                }
                .buttonStyle(.bordered)
            }
            if let destinationValidation {
                Text(destinationIsValid ? "Valid \(preferences.network.title) address" : destinationValidation.reason ?? "Enter a \(preferences.network.title) address")
                    .font(.caption)
                    .foregroundStyle(destinationIsValid ? accentColor : .red)
            }
        }
        .sendStyleCard()
    }

    private var amountCard: some View {
        VaultFundingAmountCard(amountText: $amountText, sendMax: $sendMax,
            selectedInputTotal: selectedInputTotal, feeSompi: feeSompi, changeSompi: changeSompi)
    }
    private var changeCard: some View {
        VaultFundingChangeCard(profile: profile, changeIndex: changeIndex, sendMax: sendMax,
            showingChangePicker: $showingChangePicker)
    }
    private var feeCard: some View {
        VaultFundingFeeCard(usesCustomFee: $usesCustomFee, customFeeText: $customFeeText,
            feeSompi: feeSompi, feeError: feeError)
    }

    private var destinationIsValid: Bool {
        destinationValidation?.valid == true && destinationValidation?.network == preferences.network.rawValue
    }

    private func normalizedDestination(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "kaspatest://", with: "kaspatest:", options: [.caseInsensitive])
            .replacingOccurrences(of: "kaspa://", with: "kaspa:", options: [.caseInsensitive])
    }

    private var selectedInputTotal: UInt64 {
        selectedUTXOs.reduce(0) { total, utxo in
            let sum = total.addingReportingOverflow(utxo.amount)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }

    private var changeIndex: Int {
        selectedChangeIndex ?? profile.nextChangeIndex
    }

    private func persistDraft(nonceHex: String? = nil) {
        var updated = protectedVaultStore.timeLockedSetupDraft(id: setupDraft.id) ?? setupDraft
        guard updated.fundingTransactionID == nil else { return }
        updated.destination = destination
        updated.amountText = amountText
        updated.changeAddressIndex = selectedChangeIndex
        updated.usesCustomFee = usesCustomFee
        updated.customFeeText = customFeeText
        updated.scriptVersion = reviewDescriptor?.scriptVersion ?? updated.scriptVersion
        updated.nonceHex = nonceHex ?? reviewDescriptor?.nonceHex ?? setupDraft.nonceHex
        updated.locktimeDAA = reviewDescriptor?.locktimeDAA ?? updated.locktimeDAA
        updated.ownerDerivationIndex = reviewDescriptor?.ownerDerivationIndex ?? updated.ownerDerivationIndex
        updated.ownerPublicKey = reviewDescriptor?.ownerPublicKey ?? updated.ownerPublicKey
        updated.redeemScriptHex = reviewDescriptor?.redeemScriptHex ?? updated.redeemScriptHex
        updated.vaultAddress = reviewDescriptor?.vaultAddress ?? updated.vaultAddress
        updated.amountSompi = amountSompi
        updated.selectedUTXOIDs = selectedUTXOs.map(\.id)
        updated.step = .fundingDetails
        _ = protectedVaultStore.saveTimeLockedSetupDraft(updated)
    }

    private var feeSompi: UInt64? {
        feeSompi(for: feeEstimate)
    }

    private func feeSompi(for estimate: FeeEstimate?) -> UInt64? {
        if usesCustomFee {
            guard let custom = parseAmountSompi(customFeeText), custom > 0 else { return nil }
            return custom
        }
        return estimate.flatMap { protectedVaultNormalFeeEstimate(estimate: $0, inputCount: selectedUTXOs.count) }
    }

    private var canReview: Bool {
        destinationValidation?.valid == true
            && destinationValidation?.network == preferences.network.rawValue
            && !isValidatingDestination
            && amountSompi.map { $0 > 10_000_000 } == true
            && changeSompi != nil
            && unlockDate > .now
    }

    private var canAttemptReview: Bool {
        destinationValidation?.valid == true
            && destinationValidation?.network == preferences.network.rawValue
            && !isValidatingDestination
            && amountSompi.map { $0 > 10_000_000 } == true
            && unlockDate > .now
    }

    private var amountSompi: UInt64? {
        parseAmountSompi(amountText)
    }

    private func parseAmountSompi(_ text: String) -> UInt64? {
        KasAmountFormat.parse(text)
    }

    private var changeSompi: UInt64? {
        guard let amountSompi, let feeSompi else { return nil }
        let required = amountSompi.addingReportingOverflow(feeSompi)
        guard !required.overflow, required.partialValue <= selectedInputTotal else { return nil }
        return selectedInputTotal - required.partialValue
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func plainKas(_ sompi: UInt64) -> String {
        KasAmountFormat.input(sompi)
    }

    @MainActor
    private func refreshFee() async {
        guard CovenantNetworkPolicy.supports(preferences.network) else { return }
        do {
            feeEstimate = try await engine.getFeeEstimate(nodeConfiguration: preferences.nodeConfiguration)
            feeError = nil
        } catch {
            feeEstimate = nil
            feeError = "Could not load the \(preferences.network.title) fee estimate."
        }
    }

    @MainActor
    private func prepareReview() async {
        let reviewContext = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        guard !isPreparingReview else { return }
        isPreparingReview = true
        reviewError = nil
        defer { isPreparingReview = false }
        do {
            let refreshedEstimate: FeeEstimate
            do {
                refreshedEstimate = try await engine.getFeeEstimate(
                    nodeConfiguration: preferences.nodeConfiguration
                )
            } catch {
                let message = "Fee cannot be updated. Check your network connection and try again."
                feeError = message
                reviewError = message
                return
            }
            guard let refreshedFee = feeSompi(for: refreshedEstimate), refreshedFee > 0 else {
                let message = "Fee cannot be updated. Check the selected fee and try again."
                feeError = message
                reviewError = message
                return
            }
            feeEstimate = refreshedEstimate
            feeError = nil

            if sendMax {
                guard selectedInputTotal > refreshedFee else {
                    reviewError = "Fee cannot be updated for this amount. Select more UTXOs or enter a smaller amount."
                    return
                }
                amountText = plainKas(selectedInputTotal - refreshedFee)
            }
            guard canReview else {
                reviewError = "Check the destination, amount, selected UTXOs, and unlock date before continuing."
                return
            }

            let seconds = unlockDate.timeIntervalSinceNow
            guard seconds.isFinite, seconds > 0,
                  seconds < Double(UInt64.max / 10) else {
                throw KasSignerEngine.EngineError.javascript("Choose a future unlock date.")
            }
            let score = try await engine.getTestnet10DAAScore(
                nodeConfiguration: preferences.nodeConfiguration
            )
            let saved = protectedVaultStore.timeLockedSetupDraft(id: setupDraft.id)
            let offset = UInt64(ceil(seconds * 10))
            let target = score.addingReportingOverflow(offset)
            guard !target.overflow else {
                throw KasSignerEngine.EngineError.javascript("Unlock score is out of range.")
            }
            let locktimeDAA = saved?.unlockDate == unlockDate
                ? saved?.locktimeDAA ?? target.partialValue : target.partialValue
            guard locktimeDAA > score else {
                throw KasSignerEngine.EngineError.javascript("The saved unlock score has passed. Choose a new unlock date.")
            }
            let canonicalDestination = destinationValidation?.normalized ?? destination
            let descriptor = try await engine.deriveTimeLockedDestination(
                profile: profile,
                receiveIndex: Int(saved?.ownerDerivationIndex ?? UInt32(profile.nextReceiveIndex)),
                destination: canonicalDestination,
                locktimeDAA: locktimeDAA,
                nonceHex: saved?.nonceHex ?? setupDraft.nonceHex,
                scriptVersion: saved?.effectiveScriptVersion ?? setupDraft.effectiveScriptVersion
            )
            guard descriptor.destinationAddress.caseInsensitiveCompare(canonicalDestination) == .orderedSame,
                  descriptor.locktimeDAA == locktimeDAA,
                  CovenantNetworkPolicy.hasExpectedAddressPrefix(descriptor.vaultAddress, network: preferences.network),
                  !descriptor.redeemScriptHex.isEmpty else {
                throw KasSignerEngine.EngineError.javascript("The vault rules or network do not match this account. Prepare it again.")
            }
            guard let deposit = amountSompi, let fundingJSON = descriptor.fundingDescriptorJSON else {
                throw KasSignerEngine.EngineError.invalidResponse
            }
            let prepared = try await engine.prepareVaultFundingTransaction(
                initialFee: refreshedFee, rate: usesCustomFee ? nil : refreshedEstimate.normalSompiPerGram
            ) { fee in
                let amount = sendMax ? selectedInputTotal - min(fee, selectedInputTotal) : deposit
                return try await engine.buildProtectedVaultFundingPSKB(
                    profile: profile, selectedInputs: selectedUTXOs,
                    vaultAddress: descriptor.vaultAddress, amountSompi: amount,
                    feeSompi: fee, changeIndex: changeIndex,
                    descriptorJSON: fundingJSON, requireRelayFee: false)
            }
            try CovenantNetworkPolicy.requireCurrentReview(reviewContext,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            let pricedDeposit = sendMax ? selectedInputTotal - min(prepared.feeSompi, selectedInputTotal) : deposit
            reviewFundingPlan = try ProtectedVaultFundingPlan(
                inputs: selectedUTXOs, depositSompi: pricedDeposit, feeSompi: prepared.feeSompi)
            reviewDescriptor = descriptor
            persistDraft(nonceHex: descriptor.nonceHex)
            showingReview = true
        } catch {
            reviewError = error.localizedDescription
        }
    }
}

private struct TimeLockedRuleReviewView: View {
    let profile: WalletProfile
    let draftID: UUID
    let selectedUTXOs: [WalletUTXO]
    let unlockDate: Date
    let descriptor: TimeLockedDestinationDescriptor
    let amountSompi: UInt64
    let feeSompi: UInt64
    let usesCustomFee: Bool
    let changeSompi: UInt64
    let changeIndex: Int
    let changeAddress: String?
    let onFundingComplete: (UUID, UUID, String, String?) -> Void

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var syncService: WalletSyncService
    @State private var checks: [ProtectedVaultSecurityCheck] = []
    @State private var isChecking = true
    @State private var checkError: String?
    @State private var isBuildingFunding = false
    @State private var isBroadcastingFunding = false
    @State private var fundingPSKB: String?
    @State private var showingM5Funding = false
    @State private var hardwareFundingReview: VerifiedTransactionReview?
    @State private var fundingReviewContext: VaultRefreshCoordinator.Context?
    @State private var fundingWarning: String?
    @State private var fundingSummary: PSKTSummary?
    @State private var fundingCovenantID: String?
    @State private var fundingOutputIndex: UInt32?
    @State private var fundingTransactionID: String?
    @State private var fundingError: String?

    private var usesLocalCovenantSigning: Bool {
        preferences.network == .testnet10 && profile.isLocalTestnetWallet
    }

    private var allChecksPassed: Bool {
        !checks.isEmpty && checks.allSatisfy { $0.passed == true }
    }

    var body: some View {
        Form {
            Section("Summary") {
                LabeledContent(
                    "Unlock Date",
                    value: unlockDate.formatted(date: .abbreviated, time: .shortened)
                )
                LabeledContent("DAA Score", value: descriptor.locktimeDAA.formatted())
                LabeledContent("Selected UTXOs", value: "\(selectedUTXOs.count)")
                LabeledContent("Vault Amount", value: formatKas(amountSompi))
                LabeledContent("Estimated Fee", value: formatKas(feeSompi))
            }

            Section {
                SendReviewAddressCard(
                    title: "Destination", address: descriptor.destinationAddress,
                    accessibilityLabel: "Copy destination address"
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            if changeSompi > 0, let changeAddress {
                Section {
                    SendReviewAddressCard(
                        title: "Change", address: changeAddress,
                        accessibilityLabel: "Copy change address",
                        amountText: formatKas(changeSompi)
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            Section {
                SendReviewAddressCard(
                    title: "Vault Address", address: descriptor.vaultAddress,
                    accessibilityLabel: "Copy vault address",
                    amountText: formatKas(amountSompi)
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }



            if let fundingError {
                Section {
                    Label(fundingError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if isChecking {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Verifying inputs and addresses…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if let checkError {
                Section {
                    Label(checkError, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Section {
                ProtectedVaultSecurityChecksCard(checks: checks)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listSectionSpacing(12)
        .navigationTitle("Review")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            Button {
                if allChecksPassed {
                    Task { await buildAndVerifyFunding() }
                } else {
                    Task { await runSecurityChecks() }
                }
            } label: {
                if isChecking || isBuildingFunding || isBroadcastingFunding {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                } else {
                    Text(allChecksPassed ? (usesLocalCovenantSigning ? "Broadcast Transaction" : "Sign Transaction") : "Recheck Security")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isChecking || isBuildingFunding || isBroadcastingFunding || fundingTransactionID != nil)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
        .navigationDestination(isPresented: $showingM5Funding) {
            if let review = hardwareFundingReview {
                VerifiedSigningPreparationView(
                    review: review, protectedVaultMode: true,
                    onVaultBroadcast: { signed in try await broadcastFunding(signed: signed) },
                    onVaultReviewChecks: { signed in try await verifySignedFundingReview(signed) },
                    onBroadcastComplete: { transactionID in
                        onFundingComplete(draftID, profile.id, transactionID, fundingWarning)
                    },
                    onComplete: { showingM5Funding = false }
                )
            }
        }
        .task { await runSecurityChecks() }
    }

    @MainActor
    private func buildAndVerifyFunding() async {
        let reviewContext = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        guard !isBuildingFunding, profile.network == preferences.network.rawValue, fundingTransactionID == nil else { return }
        isBuildingFunding = true
        fundingError = nil
        fundingPSKB = nil
        fundingReviewContext = nil
        fundingWarning = nil
        fundingSummary = nil
        fundingOutputIndex = nil
        defer { isBuildingFunding = false }

        await runSecurityChecks()
        guard allChecksPassed else {
            fundingError = checkError ?? "Security checks failed. Review the setup and try again."
            return
        }

        do {
            guard let activeProfile = walletStore.profiles.first(where: { $0.id == profile.id }),
                  activeProfile.changeAddresses.indices.contains(changeIndex),
                  let draft = protectedVaultStore.timeLockedSetupDraft(id: draftID),
                  draft.fundingTransactionID == nil,
                  draft.locktimeDAA == descriptor.locktimeDAA,
                  draft.vaultAddress?.caseInsensitiveCompare(descriptor.vaultAddress) == .orderedSame,
                  let fundingJSON = descriptor.fundingDescriptorJSON else {
                fundingError = "The saved vault setup changed. Go back and review it again."
                return
            }
            let plan = try ProtectedVaultFundingPlan(
                inputs: selectedUTXOs, depositSompi: amountSompi, feeSompi: feeSompi
            )
            guard plan.changeSompi == changeSompi else {
                fundingError = "The funding amount or change changed. Go back and review it again."
                return
            }
            let pskb = try await engine.buildProtectedVaultFundingPSKB(
                profile: activeProfile, selectedInputs: selectedUTXOs,
                vaultAddress: descriptor.vaultAddress, amountSompi: amountSompi,
                feeSompi: feeSompi, changeIndex: changeIndex, descriptorJSON: fundingJSON)
            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)
            _ = try ProtectedVaultFundingVerifier.verify(
                summary: summary,
                plan: plan,
                vaultAddress: descriptor.vaultAddress,
                expectedChangeAddress: changeSompi > 0 ? changeAddress : nil,
                requiresExactFee: true
            )
            guard let vaultOutput = summary.outputs?.enumerated().first(where: {
                $0.element.address?.caseInsensitiveCompare(descriptor.vaultAddress) == .orderedSame
                    && $0.element.amountSompi == amountSompi
                    && $0.element.covenantAuthorizingInput == 0
            }),
                  let covenantID = vaultOutput.element.covenantID,
                  covenantID.count == 64, covenantID.allSatisfy(\.isHexDigit) else {
                fundingError = "The funding output has no valid covenant ID."
                return
            }
            try CovenantNetworkPolicy.requireCurrentReview(reviewContext,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            fundingReviewContext = reviewContext
            fundingPSKB = pskb
            fundingSummary = summary
            fundingCovenantID = covenantID
            fundingOutputIndex = UInt32(vaultOutput.offset)
            if usesLocalCovenantSigning {
                try await signAndBroadcastLocalFunding(pskb)
            } else {
                prepareHardwareFunding()
            }
        } catch {
            fundingError = error.localizedDescription
        }
    }

    @MainActor
    private func signAndBroadcastLocalFunding(_ wire: String) async throws {
        guard usesLocalCovenantSigning,
              let current = walletStore.profiles.first(where: { $0.id == profile.id }),
              current.isLocalTestnetWallet, current.kpub == profile.kpub else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        guard await appLockService.authorizeProtectedVaultFunding() else {
            fundingError = appLockService.authenticationError.map { "Authentication failed: \($0)" }
                ?? "Authentication is required to broadcast this transaction."
            return
        }
        guard usesLocalCovenantSigning, fundingPSKB == wire else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        let mnemonic = try TestnetSeedStore.load(for: profile.id)
        let signed = try await engine.signTestnet10FundingPSKB(wire, mnemonic: mnemonic)
        _ = try await verifySignedFundingReview(signed)
        let txid = try await broadcastFunding(signed: signed)
        onFundingComplete(draftID, profile.id, txid, fundingWarning)
    }

    private func prepareHardwareFunding() {
        guard let wire = fundingPSKB, let summary = fundingSummary else { return }
        let digest = SHA256.hash(data: Data(wire.utf8)).map { String(format: "%02x", $0) }.joined()
        hardwareFundingReview = VerifiedTransactionReview(profileID: profile.id, destination: descriptor.vaultAddress,
            amountSompi: amountSompi, feeSompi: feeSompi, changeSompi: changeSompi,
            selectedInputCount: selectedUTXOs.count, selectedOutpoints: selectedUTXOs.map(\.id),
            unsignedPSKB: wire, verifiedDigest: digest, selectedInputsVerified: true,
            destinationVerified: true, changeVerified: true, feeVerified: summary.feeSompi == feeSompi,
            changeOutputs: changeSompi > 0 ? changeAddress.map {
                [PlannedChangeOutput(addressIndex: changeIndex, address: $0, amountSompi: changeSompi)]
            } ?? [] : [])
        showingM5Funding = true
    }

    @MainActor
    private func verifySignedFundingReview(_ signed: String) async throws -> [ProtectedVaultSecurityCheck] {
        guard let context = fundingReviewContext, let unsignedSummary = fundingSummary,
              fundingTransactionID == nil else {
            throw KasSignerEngine.EngineError.javascript("The funding transaction changed. Prepare it again.")
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        await runSecurityChecks()
        guard allChecksPassed else {
            throw KasSignerEngine.EngineError.javascript(checkError ?? "The funding security checks failed. Review the setup and try again.")
        }
        let summary = try await engine.summarizePSKB(signed, network: preferences.network)
        try SignedProtectedVaultFundingVerifier.verify(unsigned: unsignedSummary, signed: summary)
        let plan = try ProtectedVaultFundingPlan(inputs: selectedUTXOs, depositSompi: amountSompi, feeSompi: feeSompi)
        _ = try ProtectedVaultFundingVerifier.verify(summary: summary, plan: plan,
            vaultAddress: descriptor.vaultAddress, expectedChangeAddress: changeSompi > 0 ? changeAddress : nil,
            requiresExactFee: true)
        try await engine.verifyStandardPSKBSignatures(signed)
        _ = try await engine.finalizeSignedPSKB(signed)
        try Task.checkCancellation()
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        return checks + [
            .init(title: "Signed transaction matches reviewed funding details", passed: true),
            .init(title: "Funding signatures verified", passed: true)
        ]
    }

    @MainActor
    private func broadcastFunding(signed: String) async throws -> String {
        guard !isBroadcastingFunding, profile.network == preferences.network.rawValue,
              CovenantNetworkPolicy.supports(preferences.network), fundingTransactionID == nil,
              fundingPSKB != nil, let unsignedSummary = fundingSummary,
              let covenantID = fundingCovenantID, let fundingOutputIndex,
              let context = fundingReviewContext else {
            throw KasSignerEngine.EngineError.javascript("The funding transaction changed. Prepare it again.")
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        let nodeConfiguration = preferences.nodeConfiguration
        isBroadcastingFunding = true
        fundingWarning = nil
        defer { isBroadcastingFunding = false }
        let signedSummary = try await engine.summarizePSKB(signed, network: preferences.network)
        try SignedProtectedVaultFundingVerifier.verify(
            unsigned: unsignedSummary, signed: signedSummary
        )
        try await engine.verifyStandardPSKBSignatures(signed)
        _ = try await engine.finalizeSignedPSKB(signed)
        _ = try await protectedVaultStore.stageFundingBroadcast(id: draftID, type: .timeLocked, signed: signed,
            network: preferences.network, amount: amountSompi, fee: feeSompi, engine: engine)
        guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else {
            throw ExternalVaultDiscoveryError.changedDuringRefresh
        }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
        let txid = try await protectedVaultStore.submitFundingBroadcast(id: draftID, type: .timeLocked,
            profile: profile, network: preferences.network, engine: engine, node: nodeConfiguration,
            verifyContext: {
                try CovenantNetworkPolicy.requireCurrentReview(context,
                    current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                    accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            })
        fundingTransactionID = txid
        let vaultSaved = protectedVaultStore.storageError == nil
        let walletSaved = walletStore.recordBroadcastedTransaction(
            profileID: profile.id, transactionID: txid,
            destination: descriptor.vaultAddress, amountSompi: amountSompi,
            feeSompi: feeSompi,
            committedChangeIndices: changeSompi > 0 ? [changeIndex] : []
        )
        let ownerIndexSaved = walletStore.recordSelectedReceiveAddress(
            profileID: profile.id, index: Int(descriptor.ownerDerivationIndex)
        )
        fundingWarning = (!vaultSaved || !walletSaved || !ownerIndexSaved)
            ? "Funding was broadcast, but the local vault record could not be fully saved. Keep transaction ID \(txid) and refresh the wallet before trying again."
            : nil
        return txid
    }

    @MainActor
    private func runSecurityChecks() async {
        isChecking = true
        checkError = nil
        checks = [
            ProtectedVaultSecurityCheck(title: "Selected inputs are still unspent and unchanged", passed: nil),
            ProtectedVaultSecurityCheck(title: "Fixed destination is a valid \(preferences.network.title) address", passed: nil),
            ProtectedVaultSecurityCheck(title: "Vault address is valid on \(preferences.network.title)", passed: nil),
            ProtectedVaultSecurityCheck(title: "Covenant commits to this destination and unlock score", passed: nil),
            ProtectedVaultSecurityCheck(title: "Change address belongs to this wallet", passed: nil),
            ProtectedVaultSecurityCheck(title: "Amount, fee, and change balance to the selected inputs", passed: nil)
        ]

        var inputCheck = false
        var destinationCheck = false
        var vaultAddressCheck = false
        var covenantCheck = false
        var changeCheck = changeSompi == 0
        var totalsCheck = false

        guard CovenantNetworkPolicy.supports(preferences.network),
              profile.network == preferences.network.rawValue else {
            checkError = "The vault account must match the selected network."
            finishChecks(input: false, destination: false, vaultAddress: false, covenant: false, change: false, totals: false)
            return
        }

        await syncService.refresh(
            .init(reason: .transactionValidation, work: [.wallet]),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        if syncService.state == .connected,
           let currentUTXOs = syncService.snapshot?.utxos {
            let currentByID = Dictionary(
                currentUTXOs.map { ($0.id.lowercased(), $0) },
                uniquingKeysWith: { first, _ in first }
            )
            inputCheck = !selectedUTXOs.isEmpty
                && Set(selectedUTXOs.map { $0.id.lowercased() }).count == selectedUTXOs.count
                && selectedUTXOs.allSatisfy {
                currentByID[$0.id.lowercased()] == $0
            }
        } else {
            checkError = "Could not verify the selected UTXOs. Reconnect to \(preferences.network.title) and retry."
        }

        do {
            let result = try await engine.validateAddress(descriptor.destinationAddress)
            destinationCheck = result.valid
                && result.network == preferences.network.rawValue
                && result.normalized?.caseInsensitiveCompare(descriptor.destinationAddress) == .orderedSame
        } catch {
            checkError = checkError ?? "Could not verify the fixed destination address. Check the network and retry."
        }

        do {
            let result = try await engine.validateAddress(descriptor.vaultAddress)
            vaultAddressCheck = result.valid
                && result.network == preferences.network.rawValue
                && result.normalized?.caseInsensitiveCompare(descriptor.vaultAddress) == .orderedSame
        } catch {
            checkError = checkError ?? "Could not verify the vault address. Check the network and retry."
        }

        do {
            let derived = try await engine.deriveTimeLockedDestination(
                profile: profile,
                receiveIndex: Int(descriptor.ownerDerivationIndex),
                destination: descriptor.destinationAddress,
                locktimeDAA: descriptor.locktimeDAA,
                nonceHex: descriptor.nonceHex,
                scriptVersion: descriptor.effectiveScriptVersion
            )
            covenantCheck = derived.destinationAddress.caseInsensitiveCompare(descriptor.destinationAddress) == .orderedSame
                && derived.locktimeDAA == descriptor.locktimeDAA
                && derived.ownerDerivationIndex == descriptor.ownerDerivationIndex
                && derived.nonceHex.caseInsensitiveCompare(descriptor.nonceHex) == .orderedSame
                && derived.ownerPublicKey.caseInsensitiveCompare(descriptor.ownerPublicKey) == .orderedSame
                && derived.redeemScriptHex.caseInsensitiveCompare(descriptor.redeemScriptHex) == .orderedSame
                && derived.vaultAddress.caseInsensitiveCompare(descriptor.vaultAddress) == .orderedSame
                && derived.maximumClaimFeeSompi == descriptor.maximumClaimFeeSompi
                && CovenantNetworkPolicy.hasExpectedAddressPrefix(derived.vaultAddress, network: preferences.network)
                && !derived.redeemScriptHex.isEmpty
        } catch {
            checkError = checkError ?? "Could not re-derive the covenant. Reopen the setup and retry."
        }

        if changeSompi > 0,
           profile.changeAddresses.indices.contains(changeIndex),
           let changeAddress,
           profile.changeAddresses[changeIndex].caseInsensitiveCompare(changeAddress) == .orderedSame {
            do {
                let result = try await engine.validateAddress(changeAddress)
                changeCheck = result.valid
                    && result.network == preferences.network.rawValue
                    && result.normalized?.caseInsensitiveCompare(changeAddress) == .orderedSame
            } catch {
                checkError = checkError ?? "Could not verify the wallet change address. Select a change address and retry."
            }
        }

        let inputTotal = selectedUTXOs.reduce(UInt64(0)) { partial, utxo in
            let sum = partial.addingReportingOverflow(utxo.amount)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
        let amountAndFee = amountSompi.addingReportingOverflow(feeSompi)
        let outputTotal = amountAndFee.partialValue.addingReportingOverflow(changeSompi)
        totalsCheck = !amountAndFee.overflow && !outputTotal.overflow
            && outputTotal.partialValue == inputTotal
            && feeSompi > 0 && amountSompi > 0

        finishChecks(
            input: inputCheck,
            destination: destinationCheck,
            vaultAddress: vaultAddressCheck,
            covenant: covenantCheck,
            change: changeCheck,
            totals: totalsCheck
        )
        if !allChecksPassed, checkError == nil {
            checkError = "One or more security checks failed. Go back, review the setup, and try again."
        }
        isChecking = false
    }

    @MainActor
    private func finishChecks(
        input: Bool,
        destination: Bool,
        vaultAddress: Bool,
        covenant: Bool,
        change: Bool,
        totals: Bool
    ) {
        checks = [
            ProtectedVaultSecurityCheck(title: "Selected inputs are still unspent and unchanged", passed: input),
            ProtectedVaultSecurityCheck(title: "Fixed destination is a valid \(preferences.network.title) address", passed: destination),
            ProtectedVaultSecurityCheck(title: "Vault address is valid on \(preferences.network.title)", passed: vaultAddress),
            ProtectedVaultSecurityCheck(title: "Covenant commits to this destination and unlock score", passed: covenant),
            ProtectedVaultSecurityCheck(title: "Change address belongs to this wallet", passed: change),
            ProtectedVaultSecurityCheck(title: "Amount, fee, and change balance to the selected inputs", passed: totals)
        ]
        isChecking = false
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }
}

private struct ProtectedVaultRulesView: View {
    let profile: WalletProfile
    let onCreated: (ProtectedVault, [WalletUTXO], ProtectedVaultFundingFeeSelection) -> Void
    private let setupDraft: ProtectedVaultSetupDraft?
    @State private var needsUTXOReselection: Bool

    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var engine: KasSignerEngine
    @State private var approvedAddressCount = 1
    @State private var approvedAddresses = (0..<1).map { _ in ProtectedVaultAddressDraft() }
    @State private var delayDays = 30
    @State private var delayHours = 0
    @State private var delayMinutes = 0
    @State private var recoveryPath = ProtectedVaultRuleSelection.RecoveryPath.emergencyAnytime
    @State private var recoveryAddress = ProtectedVaultAddressDraft()
    @State private var fundingUTXOs: [WalletUTXO] = []
    @State private var submittedRules: ProtectedVaultRuleSelection?
    @State private var submittedSetupDraft: ProtectedVaultSetupDraft?
    @State private var showingCreateProtectedVault = false
    @State private var isPreparingReview = false
    @State private var preparationError: String?
    @State private var showingAddressesInfo = false
    @State private var showingSecurityDelayInfo = false
    @State private var showingRecoveryPathInfo = false
    @State private var showingVaultFlowInfo = false
    @State private var showingExpandedVaultFlow = false
    @State private var showingDraftExitPrompt = false
    @State private var shouldResumeSavedStep = false

    init(
        profile: WalletProfile,
        setupDraft: ProtectedVaultSetupDraft? = nil,
        restoredUTXOs: [WalletUTXO] = [],
        needsUTXOReselection: Bool = false,
        onCreated: @escaping (ProtectedVault, [WalletUTXO], ProtectedVaultFundingFeeSelection) -> Void
    ) {
        self.profile = profile
        self.setupDraft = setupDraft
        self.onCreated = onCreated
        _approvedAddressCount = State(initialValue: setupDraft?.approvedAddressCount ?? 1)
        let savedAddresses = setupDraft?.approvedAddresses.map { ProtectedVaultAddressDraft(address: $0) } ?? []
        _approvedAddresses = State(initialValue: savedAddresses.isEmpty
            ? (0..<max(1, setupDraft?.approvedAddressCount ?? 1)).map { _ in ProtectedVaultAddressDraft() }
            : savedAddresses)
        _delayDays = State(initialValue: setupDraft?.delayDays ?? 30)
        _delayHours = State(initialValue: setupDraft?.delayHours ?? 0)
        _delayMinutes = State(initialValue: setupDraft?.delayMinutes ?? 0)
        _recoveryPath = State(initialValue: setupDraft?.recoveryPath ?? .emergencyAnytime)
        _recoveryAddress = State(initialValue: ProtectedVaultAddressDraft(address: setupDraft?.recoveryAddress ?? ""))
        _fundingUTXOs = State(initialValue: restoredUTXOs)
        _needsUTXOReselection = State(initialValue: needsUTXOReselection)
        let shouldResume = setupDraft != nil
            && setupDraft?.step != .rules
            && !needsUTXOReselection
        _shouldResumeSavedStep = State(initialValue: shouldResume)
        _showingCreateProtectedVault = State(initialValue: shouldResume)
        if let setupDraft, shouldResume {
            var restoredRules = protectedVaultRuleSelection(from: setupDraft)
            restoredRules.fundingUTXOs = restoredUTXOs
            _submittedRules = State(initialValue: restoredRules)
            _submittedSetupDraft = State(initialValue: setupDraft)
        }
    }

    var body: some View {
        Form {
            Section {
                ZStack(alignment: .topTrailing) {
                    ProtectedVaultFlowDiagram()
                        .padding(.vertical, 6)

                    Button {
                        showingExpandedVaultFlow = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .regular))
                            .foregroundStyle(Color.secondary.opacity(0.20))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Expand Vault Flow")
                    .padding(.top, 2)
                }
                .listRowBackground(Color(.secondarySystemGroupedBackground))
            } header: {
                HStack(spacing: 6) {
                    Text("Vault Flow")
                    Button {
                        showingVaultFlowInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About the vault flow")
                }
            }

            Section {
                Picker("Approved Addresses", selection: $approvedAddressCount) {
                    ForEach(1...5, id: \.self) { count in
                        Text("\(count)").tag(count)
                    }
                }
                .pickerStyle(.menu)

                NavigationLink {
                    EnterProtectedVaultAddressesView(addresses: $approvedAddresses, addressCount: $approvedAddressCount)
                } label: {
                    Text("Enter Addresses")
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Addresses")
                    Button {
                        showingAddressesInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About approved addresses")
                }
            }

            Section {
                delayPicker("Days", selection: $delayDays, range: 0...365)
                delayPicker("Hours", selection: $delayHours, range: 0...23)
                delayPicker("Minutes", selection: $delayMinutes, range: 0...59)
            } header: {
                HStack(spacing: 6) {
                    Text("Security Delay")
                    Button {
                        showingSecurityDelayInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About the security delay")
                }
            }

            Section {
                if scriptVersion == 2 {
                    Picker("Path", selection: $recoveryPath) {
                        ForEach(ProtectedVaultRuleSelection.RecoveryPath.allCases) { path in
                            Text(path.rawValue).tag(path)
                        }
                    }
                    .pickerStyle(.menu)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowBackground(Color(.secondarySystemGroupedBackground))
                }

                NavigationLink {
                    EnterProtectedVaultRecoveryAddressView(address: $recoveryAddress)
                } label: {
                    Text("Enter Recovery Address")
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Recovery")
                    Button {
                        showingRecoveryPathInfo = true
                    } label: {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color.accentColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("About recovery")
                }
            }

            Section {
                if needsUTXOReselection {
                    Text("One or more saved funding UTXOs are no longer available. Review the selection and replace any missing inputs.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                NavigationLink {
                    SendUTXOSelectionView(
                        profile: profile,
                        transactionType: .standard,
                        clearSelectionOnAppear: true,
                        showingSendFlow: .constant(false),
                        protectedVaultSelection: { fundingUTXOs = $0 },
                        initialProtectedVaultUTXOs: fundingUTXOs
                    )
                } label: {
                    HStack {
                        Text("Select UTXOs")
                        Spacer()
                        if !fundingUTXOs.isEmpty {
                            Text("\(fundingUTXOs.count) selected")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                if let fundingTotalSompi, !fundingUTXOs.isEmpty {
                    let symbol = KaspaNetwork(rawValue: profile.network)?.currencySymbol ?? "KAS"
                    Text("Selected input total: \(KasAmountFormat.transaction(fundingTotalSompi)) \(symbol)")
                }
            }

            Section {
                Button {
                    let savedDraft = makeSetupDraft(step: .reviewDetails)
                    guard protectedVaultStore.saveSetupDraft(savedDraft) else { return }
                    submittedSetupDraft = savedDraft
                    shouldResumeSavedStep = false
                    submittedRules = ProtectedVaultRuleSelection(
                        approvedAddressCount: approvedAddressCount,
                        approvedAddresses: approvedAddresses,
                        fundingUTXOs: fundingUTXOs,
                        recoveryAddress: recoveryAddress,
                        delayDays: delayDays,
                        delayHours: delayHours,
                        delayMinutes: delayMinutes,
                        recoveryPath: recoveryPath,
                        scriptVersion: scriptVersion
                    )
                    showingCreateProtectedVault = true
                } label: {
                    Group {
                        if isPreparingReview { ProgressView() }
                        else { Text("Continue") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .controlSize(.large)
                .disabled(
                    (delayDays == 0 && delayHours == 0 && delayMinutes == 0)
                        || !approvedAddressesAreValid
                        || !recoveryAddressIsValid
                        || fundingUTXOs.isEmpty
                        || fundingTotalSompi == nil
                )
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        .navigationTitle("Vault Rules")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(
            ProtectedVaultDraftExitPrompt(
                isPresented: $showingDraftExitPrompt,
                draftID: activeSetupDraftID,
                makeDraft: { makeSetupDraft(step: .rules) }
            )
        )
        .alert("Security Delay", isPresented: $showingSecurityDelayInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Withdrawals to destinations outside your approved list first move into a delayed covenant output. The delay starts with that withdrawal transaction. Once the network reaches the required DAA score, you can broadcast a second transaction to complete the withdrawal. The time shown is an estimate; the DAA threshold is enforced at the consensus level.")
        }
        .alert("Approved Addresses", isPresented: $showingAddressesInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("Withdrawals to these addresses can be made immediately through the approved covenant path. The covenant rules are generated from the addresses you enter here. Other destinations use the security delay and require a second transaction to complete the withdrawal.")
        }
        .alert("Recovery", isPresented: $showingRecoveryPathInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(scriptVersion >= 3
                 ? "The recovery key can immediately move vault or pending funds to the recovery address."
                 : "Emergency recovery is available at either stage. Cancellation-only recovery is available after a delayed withdrawal starts.")
        }
        .alert("Vault Flow Example", isPresented: $showingVaultFlowInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("For example, you deposit 100,000 \(flowCurrencySymbol) into a protected vault and approve five destination addresses. A withdrawal to any of those five addresses can use the immediate approved path. A withdrawal to an unapproved address first broadcasts a transaction that commits to that destination and moves the funds into a pending covenant output. The security delay begins with that transaction. Once the required DAA score is reached, you broadcast a second transaction to complete the withdrawal to the chosen destination. The configured time is an estimate; the DAA threshold is enforced at the consensus level.")
        }
        .onChange(of: approvedAddressCount) { _, count in
            resizeAddressDrafts(to: count)
        }
        .onAppear {
            resizeAddressDrafts(to: approvedAddressCount)
        }
        .onChange(of: fundingUTXOs) { _, selected in
            if !selected.isEmpty { needsUTXOReselection = false }
        }
        .task {
            await revalidateRestoredAddresses()
        }
        .disabled(isPreparingReview || showingCreateProtectedVault)
        .alert("Vault Could Not Be Prepared", isPresented: Binding(
            get: { preparationError != nil },
            set: { if !$0 { preparationError = nil } }
        )) {
            Button("OK", role: .cancel) { preparationError = nil }
        } message: { Text(preparationError ?? "") }
        .task(id: showingCreateProtectedVault) {
            guard showingCreateProtectedVault, let submittedRules else { return }
            isPreparingReview = true
            defer { isPreparingReview = false }
            do {
                let vault = try await ProtectedVaultSetupPreparation.prepare(
                    profile: profile, inputs: submittedRules.fundingUTXOs, rules: submittedRules,
                    draftID: activeSetupDraftID, engine: engine,
                    walletStore: walletStore, preferences: preferences)
                guard !Task.isCancelled else { return }
                // Keep the task alive until the route callback has completed.
                let savedDraft = activeSetupDraftID.flatMap { protectedVaultStore.setupDraft(id: $0) }
                onCreated(vault, submittedRules.fundingUTXOs, ProtectedVaultFundingFeeSelection(
                    choice: VaultFundingFeeChoice(rawValue: savedDraft?.feeChoiceRawValue ?? "normal") ?? .normal,
                    customFeeText: savedDraft?.customFeeText ?? ""))
                showingCreateProtectedVault = false
                shouldResumeSavedStep = false
            } catch is CancellationError {
                showingCreateProtectedVault = false
            } catch {
                showingCreateProtectedVault = false
                preparationError = error.localizedDescription
            }
        }
        .fullScreenCover(isPresented: $showingExpandedVaultFlow) {
            ExpandedProtectedVaultFlowView()
        }
    }

    private var scriptVersion: Int {
        setupDraft?.effectiveScriptVersion ?? submittedSetupDraft?.effectiveScriptVersion
            ?? CovenantCreationPolicy.protectedScriptVersion
    }

    private var activeSetupDraftID: UUID? {
        setupDraft?.id ?? submittedSetupDraft?.id
    }

    private func makeSetupDraft(step: ProtectedVaultSetupDraft.Step) -> ProtectedVaultSetupDraft {
        let latestSavedDraft = activeSetupDraftID.flatMap { protectedVaultStore.setupDraft(id: $0) }
        return ProtectedVaultSetupDraft(
            id: activeSetupDraftID ?? UUID(),
            profileID: profile.id,
            createdAt: latestSavedDraft?.createdAt ?? setupDraft?.createdAt ?? submittedSetupDraft?.createdAt ?? .now,
            approvedAddressCount: approvedAddressCount,
            approvedAddresses: approvedAddresses.prefix(approvedAddressCount).map {
                $0.address.trimmingCharacters(in: .whitespacesAndNewlines)
            },
            recoveryAddress: recoveryAddress.address.trimmingCharacters(in: .whitespacesAndNewlines),
            recoveryPath: recoveryPath,
            delayDays: delayDays,
            delayHours: delayHours,
            delayMinutes: delayMinutes,
            selectedUTXOIDs: fundingUTXOs.map(\.id),
            feeChoiceRawValue: latestSavedDraft?.feeChoiceRawValue ?? setupDraft?.feeChoiceRawValue ?? submittedSetupDraft?.feeChoiceRawValue ?? "normal",
            customFeeText: latestSavedDraft?.customFeeText ?? setupDraft?.customFeeText ?? submittedSetupDraft?.customFeeText ?? "",
            step: step,
            scriptVersion: scriptVersion,
            fundingPreferences: latestSavedDraft?.fundingPreferences ?? setupDraft?.fundingPreferences ?? submittedSetupDraft?.fundingPreferences
        )
    }

    private func resizeAddressDrafts(to count: Int) {
        while approvedAddresses.count < count {
            approvedAddresses.append(ProtectedVaultAddressDraft())
        }
        if approvedAddresses.count > count {
            approvedAddresses.removeLast(approvedAddresses.count - count)
        }
    }

    @MainActor
    private func revalidateRestoredAddresses() async {
        for id in approvedAddresses.map(\.id) {
            guard !Task.isCancelled else { return }
            let address = Binding<String>(
                get: { approvedAddresses.first { $0.id == id }?.address ?? "" },
                set: { value in
                    guard let index = approvedAddresses.firstIndex(where: { $0.id == id }) else { return }
                    approvedAddresses[index].address = value
                })
            let state = Binding<SetupDraftAddressValidationState>(
                get: { approvedAddresses.first { $0.id == id }?.validationState ?? SetupDraftAddressValidationState() },
                set: { value in
                    guard let index = approvedAddresses.firstIndex(where: { $0.id == id }) else { return }
                    approvedAddresses[index].validationState = value
                })
            await revalidateSetupDraftAddress(address: address, state: state, network: profile.network, engine: engine)
        }
        guard !Task.isCancelled else { return }
        await revalidateSetupDraftAddress(address: $recoveryAddress.address, state: $recoveryAddress.validationState,
            network: profile.network, engine: engine)
    }

    private var approvedAddressesAreValid: Bool {
        approvedAddresses.count == approvedAddressCount
            && Set(approvedAddresses.map { $0.address.lowercased() }).count == approvedAddressCount
            && approvedAddresses.allSatisfy {
                !$0.address.isEmpty
                    && $0.validation?.valid == true
                    && $0.validation?.network == profile.network
                    && !$0.isValidating
            }
    }

    private var recoveryAddressIsValid: Bool {
        !recoveryAddress.address.isEmpty
            && !recoveryAddress.isValidating
            && recoveryAddress.validation?.valid == true
            && recoveryAddress.validation?.network == profile.network
    }

    private var fundingTotalSompi: UInt64? {
        fundingUTXOs.reduce(into: UInt64?.some(0)) { total, utxo in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(utxo.amount)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private var flowCurrencySymbol: String {
        KaspaNetwork(rawValue: profile.network)?.currencySymbol ?? "KAS"
    }

    private func delayPicker(
        _ title: String,
        selection: Binding<Int>,
        range: ClosedRange<Int>
    ) -> some View {
        LabeledContent(title) {
            Picker(title, selection: selection) {
                ForEach(range, id: \.self) { value in
                    Text("\(value)").tag(value)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
        }
    }

}

private struct ExpandedProtectedVaultFlowView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { dismiss() }

            VStack {
                Spacer(minLength: 0)
                VStack(spacing: 0) {
                    ProtectedVaultFlowDiagram(isExpanded: true)
                }
                .padding(16)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )
                .padding(.horizontal, 20)
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .onTapGesture { }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 620)
        }
    }
}

private struct ProtectedVaultFlowDiagram: View {
    var isExpanded = false
    private let accent = Color.accentColor
    private var flowText: Font { (isExpanded ? Font.callout : Font.caption).weight(.medium) }
    private var scale: CGFloat { isExpanded ? 1.25 : 1 }
    // Flip this back to true to restore the current decorative node icons.
    private let showsDecorativeIcons = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                node("UTXOs", systemImage: "square.stack.3d.up", color: accent)
                    .fixedSize(horizontal: true, vertical: false)
                Canvas { context, size in
                    var path = Path()
                    let tipX = size.width - 1
                    let shoulderX = size.width - 7
                    let middleY = size.height / 2
                    path.move(to: CGPoint(x: 0, y: middleY))
                    path.addLine(to: CGPoint(x: shoulderX, y: middleY))
                    path.addLine(to: CGPoint(x: tipX, y: middleY))
                    path.addLine(to: CGPoint(x: shoulderX, y: middleY - 4 * scale))
                    path.move(to: CGPoint(x: tipX, y: middleY))
                    path.addLine(to: CGPoint(x: shoulderX, y: middleY + 4 * scale))
                    context.stroke(
                        path,
                        with: .color(lineColor),
                        style: StrokeStyle(lineWidth: scale, lineCap: .round, lineJoin: .round)
                    )
                }
                .frame(width: isExpanded ? 118 : 158, height: 14 * scale)
                node("Protected Vault", systemImage: "lock.shield", color: accent)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
            }

            Canvas { context, size in
                var path = Path()
                let trunkX = size.width * 0.70
                let leftX = size.width * 0.18
                let rightX = size.width * 0.78
                let junctionY: CGFloat = 17 * scale
                path.move(to: CGPoint(x: trunkX, y: 9 * scale))
                path.addLine(to: CGPoint(x: trunkX, y: junctionY))
                path.move(to: CGPoint(x: leftX, y: junctionY))
                path.addLine(to: CGPoint(x: rightX, y: junctionY))
                path.move(to: CGPoint(x: leftX, y: junctionY))
                path.addLine(to: CGPoint(x: leftX, y: size.height - 10 * scale))
                path.move(to: CGPoint(x: rightX, y: junctionY))
                path.addLine(to: CGPoint(x: rightX, y: size.height - 10 * scale))
                context.stroke(
                    path,
                    with: .color(connectorColor),
                    style: StrokeStyle(lineWidth: scale, lineCap: .round, lineJoin: .round)
                )
            }
            .frame(height: 31 * scale)

            HStack(alignment: .top, spacing: 16 * scale) {
                VStack(alignment: .leading, spacing: 0) {
                    node("Approved Addresses", systemImage: "checkmark.shield.fill", color: accent)
                    Rectangle()
                        .fill(.clear)
                        .frame(width: 0.75 * scale, height: 41 * scale)
                        .overlay {
                            Rectangle()
                                .fill(connectorColor)
                                .frame(width: scale, height: 25 * scale)
                        }
                        .padding(.top, 7 * scale)
                        .padding(.leading, 21 * scale)
                    HStack(spacing: 6 * scale) {
                        if showsDecorativeIcons {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        }
                        Image(systemName: "clock.badge.checkmark")
                            .font(isExpanded ? flowText : .body)
                            .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        Text("No Security Delay")
                            .font(flowText)
                            .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                    }
                    .padding(.leading, 12 * scale)
                    .padding(.vertical, 8 * scale)
                    Rectangle()
                        .fill(.clear)
                        .frame(width: 0.75 * scale, height: 41 * scale)
                        .overlay {
                            Rectangle()
                                .fill(connectorColor)
                                .frame(width: scale, height: 25 * scale)
                        }
                        .padding(.bottom, 7 * scale)
                        .padding(.leading, 21 * scale)
                    node("Destination", systemImage: "mappin.and.ellipse", color: accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 7 * scale) {
                    node("Unapproved Destinations", systemImage: "arrow.up.right", color: accent, singleLine: true)
                        .offset(x: -8)
                    branchConnector(height: 12)
                    node("Security Delay", systemImage: "clock", color: .red)
                    branchConnector(height: 12)
                    node("Covenant Output", systemImage: "lock.shield", color: accent)
                    branchConnector(height: 18)
                    node("Destination", systemImage: "mappin.and.ellipse", color: accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var lineColor: Color { Color.secondary.opacity(0.20) }
    private var connectorColor: Color { lineColor }

    private func node(
        _ title: String,
        systemImage: String,
        color: Color,
        singleLine: Bool = false
    ) -> some View {
        HStack(spacing: 8 * scale) {
            if showsDecorativeIcons || title == "Security Delay" {
                Image(systemName: systemImage)
                    .font(isExpanded ? flowText : .body)
                    .foregroundStyle(title == "Security Delay" ? .red : color)
            }
            Text(title)
                .font(flowText)
                .foregroundStyle(.primary)
                .lineLimit(singleLine ? 1 : nil)
                .minimumScaleFactor(singleLine ? 0.82 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func branchConnector(height: CGFloat = 17) -> some View {
        Rectangle()
            .fill(connectorColor)
            .frame(width: scale, height: height * scale)
            .padding(.leading, 12 * scale)
    }
}

private struct EnterProtectedVaultAddressesView: View {
    @Binding var addresses: [ProtectedVaultAddressDraft]
    @Binding var addressCount: Int
    private struct AddressScanRequest: Identifiable {
        let id = UUID()
        let addressID: UUID
    }
    @State private var scanRequest: AddressScanRequest?
    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach($addresses) { $address in
                    let index = addresses.firstIndex(where: { $0.id == address.id }) ?? 0
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            Text("Approved Address \(index + 1)").font(.headline)
                            Spacer()
                            if index > 0 {
                                Button {
                                    addresses.removeAll { $0.id == address.id }
                                    addressCount = addresses.count
                                } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .accessibilityLabel("Remove approved address \(index + 1)")
                            }
                            if addresses.count < 5 {
                                Button {
                                    addresses.append(ProtectedVaultAddressDraft())
                                    addressCount = addresses.count
                                } label: {
                                    Image(systemName: "plus").font(.headline)
                                }
                                .accessibilityLabel("Add approved address")
                            }
                        }
                        .tint(accentColor)

                        TextField("\(preferences.network.addressPrefix)...", text: $address.address, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.subheadline, design: .monospaced))
                            .keyboardType(.asciiCapable)
                            .lineLimit(2...4)
                            .fixedSize(horizontal: false, vertical: true)
                            .modifier(SetupDraftAddressRevalidation(address: $address.address,
                                state: $address.validationState, network: preferences.network.rawValue))
                            .padding(12)
                            .background(
                                Color(.tertiarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(
                                    (address.address.isEmpty || address.validation == nil || address.isValidating)
                                        ? Color.primary.opacity(0.06)
                                        : address.validation?.valid == true
                                            && address.validation?.network == preferences.network.rawValue
                                            ? Color(red: 0.20, green: 0.62, blue: 0.57).opacity(0.75)
                                            : Color.red.opacity(0.65),
                                    lineWidth: 1
                                )
                        }

                        HStack(spacing: 10) {
                            Button {
                                setAddress(UIPasteboard.general.string ?? "", for: address.id)
                            } label: {
                                Label("Paste", systemImage: "doc.on.clipboard")
                                    .frame(maxWidth: .infinity).frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                            Button {
                                scanRequest = AddressScanRequest(addressID: address.id)
                            } label: {
                                Label("Scan QR", systemImage: "qrcode.viewfinder")
                                    .frame(maxWidth: .infinity).frame(height: 22)
                            }
                            .buttonStyle(.bordered)
                        }

                        if address.isValidating {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Checking \(preferences.network.title) address…")
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        } else if let validation = address.validation,
                                  !address.address.isEmpty {
                            let isValidMainnet = validation.valid && validation.network == preferences.network.rawValue
                            HStack(spacing: 6) {
                                Image(systemName: isValidMainnet
                                    ? "checkmark.circle.fill"
                                    : "xmark.circle.fill")
                                Text(isValidMainnet
                                    ? "Valid \(preferences.network.title) address."
                                    : (validation.reason ?? "Invalid \(preferences.network.title) address."))
                            }
                            .font(.caption)
                            .foregroundStyle(
                                isValidMainnet
                                    ? Color(red: 0.20, green: 0.62, blue: 0.57)
                                    : .red
                            )
                        }
                    }
                    .sendStyleCard()
                }

                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Covenant rule")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("These approved addresses are enforced at the consensus level and become fixed when the covenant is created. Double-check every address and make sure you understand and intend to lock in these rules.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .padding(.top, 2)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Destinations")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $scanRequest) { request in
            QRScannerView { scanned in
                guard scanRequest?.id == request.id else { return }
                setAddress(scanned, for: request.addressID)
                scanRequest = nil
            }
        }
    }

    private func setAddress(_ rawValue: String, for id: UUID) {
        guard let index = addresses.firstIndex(where: { $0.id == id }) else { return }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "kaspatest://", with: "kaspatest:", options: [.caseInsensitive])
            .replacingOccurrences(of: "kaspa://", with: "kaspa:", options: [.caseInsensitive])
        guard addresses[index].address != normalized else { return }
        addresses[index].validationState = SetupDraftAddressValidationState()
        addresses[index].address = normalized
    }
}

private struct EnterProtectedVaultRecoveryAddressView: View {
    @Binding var address: ProtectedVaultAddressDraft

    var body: some View {
        EnterProtectedVaultSingleAddressView(address: $address, title: "Approved Recovery Address",
            ruleMessage: "The selected recovery path can use this address to recover vault funds. Check it carefully; the recovery destination is fixed when the vault is created.")
    }
}

private struct EnterProtectedVaultSingleAddressView: View {
    @Binding var address: ProtectedVaultAddressDraft
    let title: String
    let ruleMessage: String
    private struct ScanRequest: Identifiable { let id = UUID() }
    @State private var scanRequest: ScanRequest?

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(title)
                        .font(.headline)

                    TextField("\(preferences.network.addressPrefix)...", text: $address.address, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.system(.subheadline, design: .monospaced))
                        .keyboardType(.asciiCapable)
                        .lineLimit(2...4)
                        .fixedSize(horizontal: false, vertical: true)
                        .modifier(SetupDraftAddressRevalidation(address: $address.address,
                            state: $address.validationState, network: preferences.network.rawValue))
                        .padding(12)
                        .background(
                            Color(.tertiarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(addressFieldBorderColor, lineWidth: 1)
                        }

                    HStack(spacing: 10) {
                        Button {
                            setAddress(UIPasteboard.general.string ?? "")
                        } label: {
                            Label("Paste", systemImage: "doc.on.clipboard")
                                .frame(maxWidth: .infinity).frame(height: 22)
                        }
                        .buttonStyle(.bordered)
                        Button {
                            scanRequest = ScanRequest()
                        } label: {
                            Label("Scan QR", systemImage: "qrcode.viewfinder")
                                .frame(maxWidth: .infinity).frame(height: 22)
                        }
                        .buttonStyle(.bordered)
                    }
                    validationMessage
                }
                .sendStyleCard()

                HStack(alignment: .top, spacing: 11) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Covenant rule")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(ruleMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .padding(.top, 2)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Destination")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $scanRequest) { request in
            QRScannerView { scanned in
                guard scanRequest?.id == request.id else { return }
                setAddress(scanned)
                scanRequest = nil
            }
        }
    }

    private func setAddress(_ rawValue: String) {
        let normalized = SetupDraftAddressValidationRequest(address: rawValue,
            network: preferences.network.rawValue).address
        guard address.address != normalized else { return }
        address.validationState = SetupDraftAddressValidationState()
        address.address = normalized
    }

    private var addressFieldBorderColor: Color {
        if address.address.isEmpty || address.validation == nil || address.isValidating { return Color.primary.opacity(0.06) }
        if address.validation?.valid == true, address.validation?.network == preferences.network.rawValue {
            return Color(red: 0.20, green: 0.62, blue: 0.57).opacity(0.75)
        }
        return Color.red.opacity(0.65)
    }

    @ViewBuilder
    private var validationMessage: some View {
        if address.isValidating {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Checking \(preferences.network.title) address…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let validation = address.validation, !address.address.isEmpty {
            let isValidMainnet = validation.valid && validation.network == preferences.network.rawValue
            HStack(spacing: 6) {
                Image(systemName: isValidMainnet ? "checkmark.circle.fill" : "xmark.circle.fill")
                Text(isValidMainnet
                    ? "Valid \(preferences.network.title) address."
                    : (validation.reason ?? "Invalid \(preferences.network.title) address."))
            }
            .font(.caption)
            .foregroundStyle(isValidMainnet ? Color(red: 0.20, green: 0.62, blue: 0.57) : .red)
        }
    }

}

private struct CreateProtectedVaultView: View {
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]
    let rules: ProtectedVaultRuleSelection
    let onCreated: (ProtectedVault) -> Void

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var priceService: PriceService
    @EnvironmentObject private var preferences: AppPreferences
    @State private var amountText = ""
    @State private var usdAmountText = ""
    @State private var amountEntryUsesUSD = false
    @State private var sendMax = false
    @State private var usesSendMaxFunding = false
    @State private var sendMaxFeeError: String?
    @State private var approvedAddresses: [ProtectedVaultAddressDraft]
    @State private var delayDays: Int
    @State private var delayHours: Int
    @State private var delayMinutes: Int
    @State private var showingReview = false

    init(
        profile: WalletProfile,
        selectedUTXOs: [WalletUTXO],
        rules: ProtectedVaultRuleSelection,
        onCreated: @escaping (ProtectedVault) -> Void
    ) {
        self.profile = profile
        self.selectedUTXOs = selectedUTXOs
        self.rules = rules
        self.onCreated = onCreated
        let addressCount = min(max(rules.approvedAddressCount, 1), 5)
        _approvedAddresses = State(
            initialValue: rules.approvedAddresses.count == addressCount
                ? rules.approvedAddresses
                : (0..<addressCount).map { _ in ProtectedVaultAddressDraft() }
        )
        _delayDays = State(initialValue: rules.delayDays)
        _delayHours = State(initialValue: rules.delayHours)
        _delayMinutes = State(initialValue: rules.delayMinutes)
    }

    private var amountIsValid: Bool {
        guard let amount = Decimal(string: amountText), amount > 0 else { return false }
        return true
    }

    private var delayIsValid: Bool {
        delayDays > 0 || delayHours > 0 || delayMinutes > 0
    }

    private var approvedAddressIsValid: Bool {
        !approvedAddresses.isEmpty
            && approvedAddresses.count <= 5
            && Set(approvedAddresses.map { normalizeAddress($0.address) }).count == approvedAddresses.count
            && approvedAddresses.allSatisfy {
                !$0.isValidating && $0.validation?.valid == true
                    && $0.validation?.network == profile.network
            }
    }

    var body: some View {
        Form {
            Section {
                Button {
                    showingReview = true
                } label: {
                    Text("Review Protected Vault")
                        .frame(maxWidth: .infinity)
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .controlSize(.large)
                .disabled(selectedUTXOs.isEmpty || !amountIsValid || !approvedAddressIsValid || !delayIsValid)
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
        .navigationTitle("Review Vault")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !sendMax else { return }
            sendMax = true
            Task { await updateAmountForSendMax(true) }
        }
        .navigationDestination(isPresented: $showingReview) {
            ReviewProtectedVaultView(
                profile: profile,
                selectedUTXOs: selectedUTXOs,
                rules: rules,
                onCreated: { vault, _, _ in onCreated(vault) }
            )
        }
    }

    private func normalizeAddress(_ rawValue: String) -> String {
        rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of: "kaspa://",
                with: "kaspa:",
                options: [.caseInsensitive]
            )
    }

    private var selectedInputTotal: UInt64 {
        selectedUTXOs.reduce(0) { total, utxo in
            let sum = total.addingReportingOverflow(utxo.amount)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private var amountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Amount")
                    .font(.headline)

                Text(availableBalanceText)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            HStack(spacing: 10) {
                TextField("0", text: amountEntryText)
                    .keyboardType(.decimalPad)
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .disabled(sendMax)

                Button {
                    toggleAmountEntryCurrency()
                } label: {
                    HStack(spacing: 7) {
                        Text(amountEntryUsesUSD ? "USD" : preferences.network.currencySymbol)
                            .font(.subheadline.weight(.semibold))

                        VStack(spacing: -3) {
                            Image(systemName: "arrow.left")
                            Image(systemName: "arrow.right")
                        }
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 15, height: 20)
                        .symbolRenderingMode(.monochrome)
                    }
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(usdSpotPrice == nil || sendMax)
                .accessibilityLabel(
                    amountEntryUsesUSD
                        ? "Amount entered in US dollars"
                        : "Amount entered in \(preferences.network.currencySymbol)"
                )
                .accessibilityHint("Double tap to switch between \(preferences.network.currencySymbol) and US dollars.")
            }
            .padding(12)
            .background(
                Color(.tertiarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .sensoryFeedback(.selection, trigger: amountEntryUsesUSD)

            Toggle("Send Max", isOn: $sendMax)
                .onChange(of: sendMax) { _, enabled in
                    Task { await updateAmountForSendMax(enabled) }
                }
                .font(.subheadline.weight(.semibold))
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                .disabled(selectedUTXOs.isEmpty)

            if sendMax && selectedInputTotal > 0 {
                Text(profile.network == preferences.network.rawValue
                    ? "Send Max reserves an estimated funding fee. The final deposit updates with the selected fee."
                    : "Send Max uses the full selected input total. The funding review will account for the transaction fee.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let sendMaxFeeError {
                Text(sendMaxFeeError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if !amountText.isEmpty && !amountIsValid {
                Text("Enter a valid amount greater than zero.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
    }

    private var amountEntryText: Binding<String> {
        Binding(
            get: { amountEntryUsesUSD ? usdAmountText : amountText },
            set: { newValue in
                if amountEntryUsesUSD {
                    usdAmountText = newValue
                    updateKASAmountFromUSD(newValue)
                } else {
                    amountText = newValue
                }
            }
        )
    }

    private var usdSpotPrice: Double? {
        guard preferences.network == .mainnet else { return nil }
        guard let price = priceService.price(for: .usd), price.isFinite, price > 0 else {
            return nil
        }
        return price
    }

    private var availableBalanceText: String {
        guard selectedInputTotal > 0 else { return "Available balance: 0 \(preferences.network.currencySymbol)" }
        if amountEntryUsesUSD, let price = usdSpotPrice {
            let kas = Double(selectedInputTotal) / 100_000_000
            return "Available balance: \((kas * price).formatted(.currency(code: "USD").precision(.fractionLength(2))))"
        }
        return "Available balance: \(KasAmountFormat.transaction(selectedInputTotal)) \(preferences.network.currencySymbol)"
    }

    private func toggleAmountEntryCurrency() {
        guard !sendMax else { return }
        if amountEntryUsesUSD {
            amountEntryUsesUSD = false
            return
        }
        guard let price = usdSpotPrice else { return }
        if let amount = parseKasTextToSompi(amountText) {
            usdAmountText = formatUSDInput(Double(amount) / 100_000_000 * price)
        } else {
            usdAmountText = ""
        }
        amountEntryUsesUSD = true
    }

    private func updateKASAmountFromUSD(_ text: String) {
        guard let price = usdSpotPrice else { return }
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else {
            amountText = ""
            return
        }
        guard let parsed = KasAmountFormat.parse(normalized),
              case let usd = Double(parsed) / 100_000_000, usd.isFinite, usd >= 0 else {
            amountText = ""
            return
        }
        let sompi = (usd / price * 100_000_000).rounded()
        guard sompi.isFinite, sompi >= 0, sompi < Double(UInt64.max) else {
            amountText = ""
            return
        }
        amountText = formatPlainKas(UInt64(sompi))
    }

    private func formatUSDInput(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...5)))
    }

    private func formatPlainKas(_ sompi: UInt64) -> String {
        KasAmountFormat.input(sompi)
    }

    private func parseKasTextToSompi(_ text: String) -> UInt64? {
        KasAmountFormat.parse(text)
    }

    @MainActor
    private func updateAmountForSendMax(_ enabled: Bool) async {
        if enabled {
            sendMaxFeeError = nil
            if profile.network == preferences.network.rawValue {
                do {
                    let estimate = try await engine.getFeeEstimate(
                        nodeConfiguration: preferences.nodeConfiguration
                    )
                    guard sendMax else { return }
                    guard let fee = protectedVaultNormalFeeEstimate(
                        estimate: estimate,
                        inputCount: selectedUTXOs.count
                    ), selectedInputTotal > fee else {
                        throw VaultFundingBuildError.invalidPlan
                    }
                    let maxDeposit = selectedInputTotal - fee
                    amountText = formatPlainKas(maxDeposit)
                    if amountEntryUsesUSD, let price = usdSpotPrice {
                        usdAmountText = formatUSDInput(Double(maxDeposit) / 100_000_000 * price)
                    }
                    usesSendMaxFunding = true
                } catch {
                    sendMax = false
                    usesSendMaxFunding = false
                    sendMaxFeeError = "Could not estimate the funding fee. Try again before using Send Max."
                }
            } else {
                amountText = formatPlainKas(selectedInputTotal)
                if amountEntryUsesUSD, let price = usdSpotPrice {
                    usdAmountText = formatUSDInput(Double(selectedInputTotal) / 100_000_000 * price)
                }
            }
        } else {
            if usesSendMaxFunding {
                amountText = ""
                usdAmountText = ""
                usesSendMaxFunding = false
            } else if parseKasTextToSompi(amountText) == selectedInputTotal {
                amountText = ""
                usdAmountText = ""
            }
        }
    }
}

@MainActor
private enum ProtectedVaultSetupPreparation {
    static func prepare(profile originalProfile: WalletProfile, inputs: [WalletUTXO],
                        rules: ProtectedVaultRuleSelection, draftID: UUID?,
                        engine: KasSignerEngine, walletStore: WalletStore,
                        preferences: AppPreferences) async throws -> ProtectedVault {
        let reviewContext = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        guard let profile = walletStore.profiles.first(where: { $0.id == originalProfile.id }),
              profile.network == preferences.network.rawValue,
              let delayDAA = delayDAA(days: rules.delayDays, hours: rules.delayHours, minutes: rules.delayMinutes)
        else { throw VaultFundingBuildError.walletStateChanged }
        let approvedAddresses = rules.approvedAddresses.prefix(rules.approvedAddressCount).map {
            $0.address.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let recoveryAddress = rules.recoveryAddress.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let recoveryPath = rules.recoveryPath
        let normalizedAddresses = approvedAddresses.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !normalizedAddresses.isEmpty,
              normalizedAddresses.count <= 5,
              Set(normalizedAddresses.map { $0.lowercased() }).count == normalizedAddresses.count
        else {
            throw KasSignerEngine.EngineError.javascript(
                "Approved addresses must be unique and limited to five."
            )
        }

        for address in normalizedAddresses {
            let validation = try await engine.validateAddress(address)
            guard validation.valid,
                  validation.network == profile.network,
                  validation.normalized?.caseInsensitiveCompare(address) == .orderedSame
            else {
                throw KasSignerEngine.EngineError.javascript(
                    "An approved destination failed address verification for \(profile.network)."
                )
            }
        }
        let normalizedRecoveryAddress = recoveryAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let recoveryValidation = try await engine.validateAddress(normalizedRecoveryAddress)
        guard recoveryValidation.valid,
              recoveryValidation.network == profile.network,
              recoveryValidation.normalized?.caseInsensitiveCompare(normalizedRecoveryAddress) == .orderedSame,
              !normalizedAddresses.contains(where: {
                  $0.caseInsensitiveCompare(normalizedRecoveryAddress) == .orderedSame
              })
        else {
            throw KasSignerEngine.EngineError.javascript(
                "The recovery address must be valid for this network and distinct from approved destinations."
            )
        }

        let derived = try await engine.deriveProtectedVault(
            profile: profile,
            receiveIndex: profile.nextReceiveIndex,
            approvedAddresses: normalizedAddresses,
            recoveryAddress: recoveryAddress,
            emergencyAnytime: recoveryPath == .emergencyAnytime,
            delayDAA: delayDAA,
            scriptVersion: rules.scriptVersion
        )
        guard !derived.redeemScriptHex.isEmpty,
              !derived.scriptHashHex.isEmpty,
              !derived.vaultAddress.isEmpty
        else {
            throw KasSignerEngine.EngineError.javascript(
                "The covenant script or its vault address could not be verified."
            )
        }
        if CovenantNetworkPolicy.supports(preferences.network) {
            guard derived.scriptVersion == rules.scriptVersion,
                  derived.recoveryAddress?.caseInsensitiveCompare(normalizedRecoveryAddress) == .orderedSame,
                  derived.recoveryPath == (recoveryPath == .emergencyAnytime
                      ? "emergencyAnytime" : "cancelPendingWithdrawal")
            else {
                throw KasSignerEngine.EngineError.javascript(
                    "The covenant did not commit the selected recovery rules."
                )
            }
        }

        let vaultAddressValidation = try await engine.validateAddress(derived.vaultAddress)
        guard vaultAddressValidation.valid,
              vaultAddressValidation.network == profile.network,
              vaultAddressValidation.normalized?.caseInsensitiveCompare(derived.vaultAddress) == .orderedSame
        else {
            throw KasSignerEngine.EngineError.javascript(
                "The derived vault address failed address verification for \(profile.network)."
            )
        }

        try CovenantNetworkPolicy.requireCurrentReview(reviewContext,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)

        try Task.checkCancellation()
        let total = try inputs.reduce(UInt64(0)) { total, input in
            let sum = total.addingReportingOverflow(input.amount)
            guard !sum.overflow else { throw VaultFundingBuildError.invalidPlan }
            return sum.partialValue
        }
        guard total > 0, total != UInt64.max else { throw VaultFundingBuildError.invalidPlan }
        // This is a send-max draft. Review Details computes the deposit from the
        // selected fee before PSKB construction; no fee is charged at this stage.
        return ProtectedVault(
            id: draftID ?? UUID(), profileID: profile.id,
            amount: Decimal(total) / Decimal(100_000_000), usesSendMaxFunding: true,
            approvedAddresses: approvedAddresses, recoveryAddress: recoveryAddress,
            recoveryPath: recoveryPath, delayDays: rules.delayDays,
            delayHours: rules.delayHours, delayMinutes: rules.delayMinutes,
            ownerDerivationIndex: derived.ownerDerivationIndex, ownerPublicKey: derived.ownerPublicKey,
            redeemScriptHex: derived.redeemScriptHex, vaultAddress: derived.vaultAddress,
            scriptVersion: derived.scriptVersion
        )
    }

    private static func delayDAA(days delayDays: Int, hours delayHours: Int, minutes delayMinutes: Int) -> UInt64? {
        let dayMinutes = delayDays.multipliedReportingOverflow(by: 24 * 60)
        guard !dayMinutes.overflow else { return nil }
        let hourMinutes = delayHours.multipliedReportingOverflow(by: 60)
        guard !hourMinutes.overflow else { return nil }
        let daysAndHours = dayMinutes.partialValue.addingReportingOverflow(hourMinutes.partialValue)
        guard !daysAndHours.overflow else { return nil }
        let totalMinutes = daysAndHours.partialValue.addingReportingOverflow(delayMinutes)
        guard !totalMinutes.overflow, totalMinutes.partialValue > 0 else { return nil }
        let daa = UInt64(totalMinutes.partialValue).multipliedReportingOverflow(by: 60 * 10)
        return daa.overflow ? nil : daa.partialValue
    }
}

// Retains the legacy entry point without either redundant review screen.
private struct ReviewProtectedVaultView: View {
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]
    let rules: ProtectedVaultRuleSelection
    let onCreated: (ProtectedVault, [WalletUTXO], ProtectedVaultFundingFeeSelection) -> Void
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var preferences: AppPreferences
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
            else { ProgressView() }
        }
        .navigationTitle("Review Details")
        .task {
            do {
                let vault = try await ProtectedVaultSetupPreparation.prepare(
                    profile: profile, inputs: selectedUTXOs, rules: rules, draftID: nil,
                    engine: engine, walletStore: walletStore, preferences: preferences)
                onCreated(vault, selectedUTXOs, ProtectedVaultFundingFeeSelection())
            } catch { errorMessage = error.localizedDescription }
        }
    }
}

private struct ProtectedVaultDetailView: View {
    let vault: ProtectedVault
    var isArchived = false
    let onFund: () -> Void
    let onSpend: () -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @StateObject private var fundingRetry = VaultFundingRetryCoordinator()
    @State private var showingDeleteConfirmation = false
    @State private var showingArchiveConfirmation = false
    @State private var showingRenamePrompt = false
    @State private var showingConsensusDetails = false
    @State private var renameText = ""
    @State private var deletionError: String?
    @State private var isRefreshing = false
    @State private var showingRefreshDetails = false
    @State private var currentVaultOutputs: [WalletUTXO] = []

    var body: some View {
        let refreshState = protectedVaultStore.refreshState(for: vault.id)
        let verifyingBroadcast = protectedVaultStore.postBroadcastVerificationTokens[vault.id] != nil
        let balance = vault.status == .spent ? Decimal.zero : (vault.lockedAmount ?? vault.amount)
        let mature = ProtectedVaultMaturityPresentation.isMature(vault, info: refreshState.lastSuccessfulInfo,
            network: preferences.network.title, nodeLabel: ProtectedVaultNodeLabel.make(preferences: preferences))
        let hasMatureReview = mature && vault.pendingWithdrawals.filter(\.isActive).allSatisfy {
            ProtectedVaultMaturityPresentation.hasReview($0, info: refreshState.lastSuccessfulInfo)
        }
        Form {
            if let storageError = protectedVaultStore.storageError {
                Section {
                    Text(storageError).foregroundStyle(.red)
                    if protectedVaultStore.canRetryStorage {
                        Button("Retry Vault Storage") { Task { await refreshVault() } }
                            .disabled(isRefreshing)
                    }
                }
            }
            Section {
                LabeledContent {
                    if verifyingBroadcast {
                        Text("Verifying Broadcast…").foregroundStyle(.secondary)
                    } else if vault.status == .fundingBroadcast, let attempt = vault.fundingAttempt {
                        Text(attempt.acknowledged ? "Awaiting Confirmation" : "Funding Unconfirmed")
                            .foregroundStyle(.secondary)
                    } else if refreshState.statusTitle(lastKnown: vault.status.title) == "Unavailable" {
                        Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else if vault.status == .spent || vault.status == .active || mature {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                            Text(vault.status == .spent ? "Spent" : (mature ? "Active" : "Secured"))
                        }
                        .fixedSize()
                        .foregroundStyle(.green)
                    } else {
                        Text(vault.status.title)
                            .foregroundStyle(vault.status == .localDraft ? .orange : .primary)
                    }
                } label: {
                    Text("Status")
                }
                LabeledContent("Balance", value: "\(KasAmountFormat.decimal(balance)) \(preferences.network.currencySymbol)")
                LabeledContent("Approved Addresses", value: "\(vault.approvedAddresses.count)")
                LabeledContent(
                    "Security Delay",
                    value: vault.delaySummary.isEmpty ? "None" : vault.delaySummary
                )
                LabeledContent(
                    vault.effectiveScriptVersion >= 3 ? "Recovery" : "Recovery Path",
                    value: vault.effectiveScriptVersion >= 3 ? "Available" : (vault.recoveryPath?.rawValue ?? "Not configured")
                )
                LabeledContent(
                    "Created",
                    value: (vault.fundedAt ?? vault.createdAt).formatted(date: .abbreviated, time: .shortened)
                )
                DisclosureGroup("On-Chain Data", isExpanded: $showingRefreshDetails) {
                    VStack(alignment: .leading, spacing: 6) {
                        if verifyingBroadcast {
                            ProgressView("Verifying broadcast…")
                        } else if refreshState.isRefreshing {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.clockwise")
                                Text("Refreshing on-chain data…")
                            }
                                .foregroundStyle(.secondary)
                        } else if !refreshState.isStale,
                                  refreshState.lastSuccessfulInfo != nil {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                Text("On-chain data verified")
                            }
                                .foregroundStyle(.green)
                        } else if !refreshState.isStale {
                            HStack(spacing: 6) {
                                Image(systemName: "questionmark.circle")
                                Text("On-chain state not checked yet")
                            }
                                .foregroundStyle(.secondary)
                        }
                        if let info = refreshState.lastSuccessfulInfo {
                            Text("Last verified: \(info.network) · \(info.nodeLabel) · \(info.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                }
                if refreshState.isStale && !verifyingBroadcast {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(
                            refreshState.lastSuccessfulInfo == nil
                                ? "On-chain state not verified"
                                : "Showing last verified data",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(.orange)
                        if let errorMessage = refreshState.errorMessage {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("Retry") {
                            Task { await refreshVault() }
                        }
                        .disabled(isRefreshing)
                    }
                    .font(.subheadline)
                }
            } header: {
                vaultSummaryHeader(isArchived: isArchived || vault.archivedAt != nil)
            }

            if let vaultAddress = vault.vaultAddress {
                Section {
                    SendReviewAddressCard(
                        title: "Vault Address",
                        address: vaultAddress,
                        accessibilityLabel: "Copy vault address",
                        amountText: "\(KasAmountFormat.decimal(balance)) \(preferences.network.currencySymbol)"
                    )
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            if let transactionID = vault.fundingTransactionID {
                transactionCard(title: "Vault Funding Transaction", transactionID: transactionID)
                    .padding(.top, -6)
            }

            let unsupportedDeposits = ProtectedVaultStageOutput.classify(currentVaultOutputs)
                .filter { !$0.isCovenantTagged }
            if !unsupportedDeposits.isEmpty {
                Section("Unsupported Deposits") {
                    Text("These outputs are at the vault address but are not covenant-tagged, so they cannot be spent through the protected-vault flow. They do not prevent spending a separately selected covenant output.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    ForEach(unsupportedDeposits) { output in
                        LabeledContent(
                            "\(formatTKAS(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))",
                            value: "Unsupported"
                        )
                    }
                }
            }

            let receipts = (vault.spendReceipts ?? []).filter { receipt in
                receipt.kind == .approved || receipt.kind == .recovery
                    || (receipt.invalidatedAt != nil && receipt.kind != .timeClaim
                        && !(vault.status == .spent && vault.pendingWithdrawals.contains(where: {
                            $0.transactionID == receipt.transactionID || $0.completionTransactionID == receipt.transactionID
                        })))
            }
            ForEach(receipts) { receipt in
                transactionCard(title: receipt.invalidatedAt == nil ? "Withdrawal Transaction" : "Reverted Transaction",
                    transactionID: receipt.transactionID)
            }
            if vault.status == .spent {
                if receipts.isEmpty, let transactionID = vault.approvedWithdrawalTransactionID {
                    transactionCard(title: "Withdrawal Transaction", transactionID: transactionID)
                }
                ForEach(vault.pendingWithdrawals) { withdrawal in
                    if !withdrawal.transactionID.isEmpty {
                        transactionCard(
                            title: withdrawal.startInvalidatedAt == nil ? "Withdrawal Initiated (1 of 2)" : "Reverted Withdrawal Initiation",
                            transactionID: withdrawal.transactionID
                        )
                    }
                    if let transactionID = withdrawal.completionTransactionID,
                       !transactionID.isEmpty {
                        transactionCard(
                            title: (vault.spendReceipts ?? []).contains(where: { $0.transactionID == transactionID && $0.invalidatedAt != nil })
                                ? "Reverted Withdrawal Completion" : pendingWithdrawalCompletionTitle(for: withdrawal),
                            transactionID: transactionID
                        )
                    }
                }
            }

            Section {
                if hasConsensusDetails {
                    Button {
                        showingConsensusDetails = true
                    } label: {
                        HStack {
                            Text("Advanced")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }

            if hasMatureReview {
                Section {
                    ProtectedVaultSecurityChecksCard(checks: matureProtectedVaultChecks())
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            if !mature, let pending = vault.pendingWithdrawals.last(where: { $0.isActive }) {
                Section("Security Delay in Progress") {
                    Text("Waiting for the configured delay to finish.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ProtectedVaultAddressDisplayCard(title: "Committed Destination", address: pending.destinationAddress)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    if !pending.transactionID.isEmpty {
                        Link("View withdrawal transaction", destination: preferences.explorer.transactionURL(pending.transactionID, network: preferences.network))
                    }
                }
            }

            let hasCovenantOutput = ProtectedVaultStageOutput.classify(currentVaultOutputs)
                .contains { $0.isCovenantTagged }
            if vault.status == .active ||
                vault.status == .pendingWithdrawal ||
                hasCovenantOutput {
                Section {
                    Button(action: onSpend) {
                        Text("Spend from Vault")
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                    .disabled(!CovenantNetworkPolicy.supports(preferences.network))
                    .controlSize(.large)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } else if vault.status == .localDraft {
                Section {
                    Button(action: onFund) {
                        Text("Fund Protected Vault")
                            .frame(maxWidth: .infinity)
                    }
                    .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                    .disabled(!CovenantNetworkPolicy.supports(preferences.network))
                    .controlSize(.large)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

        }
        .listSectionSpacing(12)
        .navigationTitle("Vault Status")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshVault() }
        .refreshable { await refreshVault() }
        .navigationDestination(isPresented: $showingConsensusDetails) {
            ProtectedVaultConsensusDetailsView(
                vault: vault,
                outputs: currentVaultOutputs
            )
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if protectedVaultStore.fundingAttempt(id: vault.id, type: .protected) != nil {
                        Button("Retry Funding", systemImage: "arrow.clockwise") {
                            Task { await retryFunding() }
                        }
                        .disabled(fundingRetry.isWorking || isRefreshing)
                    }
                    Button("Rename Vault", systemImage: "pin") {
                        renameText = vault.displayName
                        showingRenamePrompt = true
                    }
                    if isArchived || vault.archivedAt != nil {
                        Button {
                            if protectedVaultStore.setArchived(false, for: vault.id, type: .protected) {
                                dismiss()
                            }
                        } label: {
                            Label("Restore Vault", systemImage: "arrow.uturn.backward")
                        }
                    } else {
                        if vault.status == .localDraft {
                            Button(role: .destructive) {
                                showingDeleteConfirmation = true
                            } label: {
                                Label("Delete Vault Draft", systemImage: "trash")
                                    .foregroundStyle(.red)
                            }
                        } else {
                            Button {
                                showingArchiveConfirmation = true
                            } label: {
                                Label("Archive Vault", systemImage: "archivebox")
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Vault Options")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") {
                    Task { await refreshVault() }
                }
                .disabled(isRefreshing)
            }
        }
        .confirmationDialog(
            deleteConfirmationTitle,
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button(deleteConfirmationAction, role: .destructive) {
                guard protectedVaultStore.cancelProtectedDraft(id: vault.id) else {
                    deletionError = protectedVaultStore.storageError ?? "This vault has funding activity and cannot be deleted as a draft."
                    return
                }
                dismiss()
            }
        } message: {
            Text(deleteConfirmationMessage)
        }
        .confirmationDialog(
            "Archive this vault?",
            isPresented: $showingArchiveConfirmation,
            titleVisibility: .visible
        ) {
            Button("Archive Vault") {
                if protectedVaultStore.setArchived(true, for: vault.id, type: .protected) {
                    dismiss()
                }
            }
        } message: {
            Text("Archiving hides this vault from Active Vaults. Its saved details remain available in Archived, and no on-chain funds are moved or recovered.")
        }
        .alert("Draft Could Not Be Deleted", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) { deletionError = nil }
        } message: { Text(deletionError ?? "") }
        .modifier(VaultFundingRetryAlert(coordinator: fundingRetry, retry: {
            Task { await retryFunding() }
        }))
        .alert("Rename Vault", isPresented: $showingRenamePrompt) {
            TextField("Vault name", text: $renameText)
                .textInputAutocapitalization(.words)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                protectedVaultStore.rename(id: vault.id, to: renameText)
            }
            .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Choose a name for this vault.")
        }
    }

    @MainActor private func retryFunding() async {
        await retrySavedVaultFunding(id: vault.id, profileID: vault.profileID, type: .protected,
            coordinator: fundingRetry, store: protectedVaultStore, engine: engine, preferences: preferences,
            walletStore: walletStore, appLock: appLockService, syncService: syncService,
            refresh: { await refreshVault() })
    }

    @MainActor
    private func refreshVault() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        currentVaultOutputs = []
        do {
            currentVaultOutputs = try await protectedVaultStore.refreshOnChain(id: vault.id, engine: engine, preferences: preferences)
        } catch {
            // Historical failures remain visible through the store. Positive
            // source evidence can independently keep a withdrawal available.
            guard let address = vault.vaultAddress, let redeem = vault.redeemScriptHex else { return }
            do {
                let script = try await engine.vaultLiveOutputScript(redeem: redeem, address: address, network: preferences.network)
                let live = try await engine.syncAddress(address, nodeConfiguration: preferences.nodeConfiguration)
                let verified = try VaultLiveOutputVerifier.verified(live.utxos, script: script)
                guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration) else { return }
                currentVaultOutputs = verified
            } catch {
                // Keep the existing explicit unavailable state; never retain
                // outputs from a previous node or network after a failed check.
                currentVaultOutputs = []
            }
        }
    }

    private func formatTKAS(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func shortOutpoint(_ outpoint: String) -> String {
        guard outpoint.count > 20 else { return outpoint }
        return "\(outpoint.prefix(10))…\(outpoint.suffix(8))"
    }

    private func transactionCard(title: String, transactionID: String) -> some View {
        VaultTransactionCard(
            title: title,
            transactionID: transactionID,
            transactionURL: preferences.explorer.transactionURL(
                transactionID,
                network: preferences.network
            )
        )
    }

    private func pendingWithdrawalCompletionTitle(
        for withdrawal: ProtectedVault.PendingWithdrawal
    ) -> String {
        switch withdrawal.completionOutcome {
        case .some(.recovery):
            return "Recovery Transaction (Canceled Withdrawal)"
        case .some(.delayCompleted):
            return "Withdrawal Completion Transaction (Security Delay Satisfied)"
        case .none:
            guard let transactionID = withdrawal.completionTransactionID,
                  let transaction = walletStore.transactions.first(where: {
                      $0.transactionID.caseInsensitiveCompare(transactionID) == .orderedSame
                  }) else {
                return "Withdrawal Completed (2 of 2)"
            }

            let destination = transaction.destination
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if let recoveryAddress = vault.recoveryAddress,
               destination == recoveryAddress
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() {
                return "Recovery Transaction (Canceled Withdrawal)"
            }
            if destination == withdrawal.destinationAddress
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                return "Withdrawal Completion Transaction (Security Delay Satisfied)"
            }
            return "Withdrawal Completed (2 of 2)"
        }
    }

    private var hasConsensusDetails: Bool {
        vault.fundingTransactionID != nil
            || !vault.fundingOutpoints.isEmpty
            || !vault.covenantIDs.isEmpty
            || vault.approvedWithdrawalTransactionID != nil
            || !vault.pendingWithdrawals.isEmpty
    }

    private var deleteConfirmationTitle: String {
        "Delete this vault draft?"
    }

    private var deleteConfirmationAction: String {
        "Delete Draft"
    }

    private var deleteConfirmationMessage: String {
        "This deletes the unfunded vault setup draft from this app."
    }
}

private struct ProtectedVaultConsensusDetailsView: View {
    let vault: ProtectedVault
    let outputs: [WalletUTXO]

    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        List {
            Section("On-chain Outputs") {
                if outputs.isEmpty {
                    Text(vault.status == .spent
                         ? "No live vault outputs remain for this spent vault. The saved covenant script is available below."
                         : "No live vault outputs are loaded. Return to the vault and refresh, then open Advanced again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(outputs.enumerated()), id: \.element.id) { index, output in
                        outputCard(output, index: index)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
            }

            Section("Covenant Script") {
                if let script = vault.redeemScriptHex, !script.isEmpty {
                    LabeledContent("Redeem script", value: "Saved")
                    LabeledContent("Script size", value: "\(script.count / 2) bytes")
                    DisclosureGroup("View redeem script") {
                        Text(script)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .lineSpacing(3)
                            .padding(.vertical, 6)
                    }
                } else {
                    LabeledContent("Redeem script", value: "Unavailable")
                }
            }

        }
        .listStyle(.insetGrouped)
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func outputCard(_ output: WalletUTXO, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Output \(index + 1)")
                    .font(.headline)
                Spacer()
                Label(
                    output.covenantID == nil ? "ID Missing" : "ID Present",
                    systemImage: output.covenantID == nil ? "exclamationmark.circle.fill" : "checkmark.circle.fill"
                )
                .font(.subheadline.weight(.medium))
                .foregroundStyle(
                    output.covenantID == nil
                        ? .orange
                        : Color(red: 0.20, green: 0.62, blue: 0.57)
                )
            }

            LabeledContent(
                "Value",
                value: "\(KasAmountFormat.transaction(output.amount)) \(preferences.network.currencySymbol)"
            )
            LabeledContent("DAA score", value: output.blockDAAScore.formatted())

            VStack(alignment: .leading, spacing: 5) {
                Text("Outpoint")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(output.id)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Link(
                    destination: preferences.explorer.transactionURL(
                        output.txID,
                        network: preferences.network
                    )
                ) {
                    Label("View transaction", systemImage: "arrow.up.right.square")
                        .font(.footnote.weight(.medium))
                }
            }

            if let covenantID = output.covenantID {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Covenant ID")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(covenantID)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .lineSpacing(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
        .padding(.vertical, 5)
    }

}

private struct TestnetProtectedVaultSpendView: View {
    private struct PreparedSpend {
        let selection: ProtectedVaultWithdrawalReviewSelection
        let generation: UUID
        let unsignedPSKB: String
        let signingProfileID: UUID
        let signingChain: UInt32
        let signingIndex: UInt32
        let path: SpendPath
        let destination: String
        let outputAddress: String
        let amountSompi: UInt64
        let feeSompi: UInt64
        let sourceAddress: String
        let sourceOutpoint: String
        let sourceUTXO: WalletUTXO
        let network: KaspaNetwork
        let pendingDescriptor: ProtectedVaultPendingDescriptor?
        let pendingID: UUID?
    }

    private enum SpendPath: String, CaseIterable, Identifiable {
        case approved = "Approved destination"
        case beginDelay = "Other Destination (Security Delay Required)"
        case emergency = "Emergency recovery"
        case mature = "Complete delayed withdrawal"
        case cancel = "Cancel to recovery address"
        var id: Self { self }
        var runtimePath: String {
            switch self {
            case .approved: "approved"
            case .beginDelay: "beginDelay"
            case .emergency: "emergency"
            case .mature: "mature"
            case .cancel: "cancel"
            }
        }
    }

    let vaultID: UUID
    let onBroadcast: (String, String?, Bool) -> Void
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @State private var path: SpendPath = .approved
    @State private var approvedAddress = ""
    @State private var otherAddress = ProtectedVaultAddressDraft()
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var transactionID: String?
    @State private var feeSompi: UInt64 = 500_000
    @State private var showingDAAThresholdInfo = false
    @State private var showingLowerFeeConfirmation = false
    @State private var lowerFeeProposal: PreparedVaultTransaction?
    @State private var stageOutputs: [ProtectedVaultStageOutput] = []
    @State private var selectedStageOutpoint = ""
    @State private var selectedPendingID: UUID?
    @State private var pendingCurrentDAA: UInt64?
    @State private var pendingDAAObservedAt: Date?
    @State private var preparedSpend: PreparedSpend?
    @State private var hardwareSession: VaultHardwareSigningSession?
    @State private var showingM5Signing = false
    @State private var hardwareSignedSpend: (original: String, signed: String)?
    @StateObject private var reviewCoordinator = ProtectedVaultWithdrawalReviewCoordinator()
    @State private var isInitializingReview = true
    @State private var initialLoadTask: Task<Void, Never>?
    @State private var isReviewVisible = false
    @State private var isPreparingHardware = false
    @State private var isBroadcastingPrepared = false
    @State private var hardwareSessionGeneration: UUID?
    @State private var lowerFeeSelection: ProtectedVaultWithdrawalReviewSelection?
    @State private var didInitializePendingSpendPath = false

    private var vault: ProtectedVault? {
        protectedVaultStore.vaults.first { $0.id == vaultID }
    }

    private var activePending: [ProtectedVault.PendingWithdrawal] {
        vault?.pendingWithdrawals.filter { $0.isActive && $0.pendingOutpoint != nil } ?? []
    }
    private var selectedPending: ProtectedVault.PendingWithdrawal? {
        if let selectedPendingID { return activePending.first { $0.id == selectedPendingID } }
        return activePending.count == 1 ? activePending[0] : nil
    }

    private var spendableStageOutputs: [ProtectedVaultStageOutput] {
        stageOutputs.filter { $0.canCoverFee(1) }
    }

    private var unsupportedStageOutputs: [ProtectedVaultStageOutput] {
        stageOutputs.filter { !$0.isCovenantTagged }
    }

    private var selectedStageOutput: ProtectedVaultStageOutput? {
        if spendableStageOutputs.count == 1 { return spendableStageOutputs[0] }
        return spendableStageOutputs.first { $0.id == selectedStageOutpoint }
    }

    private var availablePaths: [SpendPath] {
        guard let vault else { return [] }
        var paths: [SpendPath] = []
        if vault.status != .pendingWithdrawal || !vault.fundingOutpoints.isEmpty {
            paths = [.approved, .beginDelay]
            if vault.recoveryPath == .emergencyAnytime && recoveryWalletAvailable { paths.append(.emergency) }
        }
        if !activePending.isEmpty {
            paths.append(.mature)
            if recoveryWalletAvailable { paths.append(.cancel) }
        }
        return paths
    }

    private var recoveryWalletAvailable: Bool {
        guard let recovery = vault?.recoveryAddress else { return false }
        return walletStore.profiles.contains { profile in
            profile.network == preferences.network.rawValue
                && (profile.receiveAddresses + profile.changeAddresses).contains {
                    $0.caseInsensitiveCompare(recovery) == .orderedSame
                }
        }
    }

    var body: some View {
        Form {
            if let vault {
                if vault.status == .spent && spendableStageOutputs.isEmpty {
                    Section("Withdrawal Complete") {
                        Text("The vault output has been spent.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Section("Summary") {
                        if hardwareSignedSpend == nil {
                            Picker("Action", selection: $path) {
                                ForEach(availablePaths) { option in
                                    Text(spendPathTitle(option)).tag(option)
                                }
                            }
                            .pickerStyle(.navigationLink)
                            if (path == .mature || path == .cancel) && activePending.count > 1 {
                                Picker("Withdrawal", selection: $selectedPendingID) {
                                    Text("Select a withdrawal").tag(UUID?.none)
                                    ForEach(activePending) { pending in
                                        Text(shortOutpoint(pending.pendingOutpoint ?? pending.id.uuidString))
                                            .tag(Optional(pending.id))
                                    }
                                }
                                .pickerStyle(.navigationLink)
                            }
                            if spendableStageOutputs.count > 1 {
                                Picker("Covenant Output", selection: $selectedStageOutpoint) {
                                    Text("Select an output").tag("")
                                    ForEach(spendableStageOutputs) { output in
                                        Text("\(formatTKAS(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))")
                                            .tag(output.id)
                                    }
                                }
                                .pickerStyle(.navigationLink)
                            } else if spendableStageOutputs.count == 1,
                                      let output = spendableStageOutputs.first {
                                LabeledContent("Covenant Output", value: "\(formatTKAS(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))")
                            } else {
                                Text("No spendable covenant-tagged output is currently available at this stage.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else if let preparedSpend, preparedSpend.path != .mature {
                            LabeledContent("Spending Path", value: spendPathTitle(preparedSpend.path))
                        }
                        if path != .approved {
                            LabeledContent("Transaction", value: transactionSummaryTitle(for: path))
                        }
                        LabeledContent(preparedSpend == nil ? "Estimated Amount" : "Amount to Send", value: preparedSpend.map { formatTKAS($0.amountSompi) }
                            ?? estimatedAmountText(for: vault))
                        LabeledContent(preparedSpend == nil ? "Estimated Fee" : "Network Fee", value: formatTKAS(preparedSpend?.feeSompi ?? feeSompi))
                        if path == .mature || path == .cancel, let pending = selectedPending {
                            LabeledContent("Transaction Progress", value: "1 of 2 · Security delay started")
                            TimelineView(.periodic(from: .now, by: 1)) { context in
                                LabeledContent("Security Delay") {
                                    Text(remainingDelayText(for: pending, delayDAA: delayDAA(for: vault), at: context.date))
                                        .foregroundStyle(.red)
                                        .monospacedDigit()
                                }
                            }
                            LabeledContent {
                                if let block = pending.pendingBlockDAAScore,
                                   let threshold = CovenantDAAMaturity.pendingThreshold(blockDAA: block, delayDAA: delayDAA(for: vault)) {
                                    Text(threshold.formatted())
                                } else {
                                    Text(pending.pendingBlockDAAScore == nil
                                        ? "Waiting for confirmation" : "Unavailable · refresh vault")
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text("Spendable at DAA score")
                                    Button { showingDAAThresholdInfo = true } label: {
                                        Image(systemName: "info.circle")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("About the spendable DAA score")
                                }
                            }
                        } else {
                            LabeledContent("Security Delay", value: path == .beginDelay ? vault.delaySummary : "None")
                        }
                        if hardwareSignedSpend == nil {
                            if path == .approved {
                                Picker(
                                    vault.approvedAddresses.count == 1 ? "Approved Destination" : "Approved Destinations",
                                    selection: Binding(
                                        get: { vault.approvedAddresses.contains(approvedAddress)
                                            ? approvedAddress : (vault.approvedAddresses.first ?? "") },
                                        set: { approvedAddress = $0 }
                                    )
                                ) {
                                    ForEach(vault.approvedAddresses, id: \.self) { address in
                                        Text(address).tag(address)
                                    }
                                }
                                .pickerStyle(.navigationLink)
                            } else if path == .beginDelay {
                                NavigationLink {
                                    EnterProtectedVaultSingleAddressView(address: $otherAddress, title: "Destination",
                                        ruleMessage: "This withdrawal starts a security delay. The destination becomes fixed when the delayed withdrawal is broadcast.")
                                } label: {
                                    Text("Enter Destination")
                                        .foregroundStyle(needsWithdrawalDestination ? Color.red : Color.primary)
                                }
                            }
                        }
                    }
                    .disabled(isPreparingHardware || isBroadcastingPrepared)
                    if let destination = reviewDestinationAddress, !destination.isEmpty {
                        Section {
                            ProtectedVaultAddressDisplayCard(title: reviewDestinationTitle, address: destination)
                                .listRowInsets(EdgeInsets())
                                .listRowBackground(Color.clear)
                        }
                    }
                    if hardwareSignedSpend == nil && !unsupportedStageOutputs.isEmpty {
                        Section("Unsupported Deposits") {
                            Text("These deposits are not covenant-tagged and cannot be spent through this vault flow. They are excluded from the output choices above.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            ForEach(unsupportedStageOutputs) { output in
                                LabeledContent(
                                    "\(formatTKAS(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))",
                                    value: "Unsupported"
                                )
                            }
                        }
                    }
                    // The completion path is progress-only until it can enter preparation.
                    // Recovery remains a signable transaction during the countdown.
                    if path != .mature || hasVerifiedMaturity {
                        Section {
                            Group {
                                if needsWithdrawalDestination {
                                    VStack(alignment: .leading, spacing: 12) {
                                        Text("Security Checks")
                                            .font(.title3.weight(.semibold))
                                        Label("Enter a destination to run security checks.", systemImage: "exclamationmark.circle")
                                            .font(.subheadline)
                                            .foregroundStyle(.red)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(16)
                                    .background(Color(.secondarySystemGroupedBackground),
                                        in: RoundedRectangle(cornerRadius: 15, style: .continuous))
                                } else {
                                    ProtectedVaultSecurityChecksCard(checks: withdrawalReviewChecks)
                                }
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                    }
                    Section {
                        if hardwareSignedSpend != nil {
                            Button { Task { await broadcastPreparedSpend() } } label: {
                                BroadcastTransactionLabel(isBusy: isWorking)
                            }
                            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                            .disabled(isWorking)
                        } else {
                            if path == .mature, let pending = selectedPending, let vault = self.vault {
                                TimelineView(.periodic(from: .now, by: 1)) { clock in
                                    let ready = pending.pendingBlockDAAScore != nil && pendingCurrentDAA != nil
                                        && remainingDelaySeconds(for: pending, delayDAA: delayDAA(for: vault), at: clock.date) <= 0
                                    spendActionButton
                                        .disabled(!ready)
                                        .task(id: ready) {
                                            if ready { requestReviewPreparation() }
                                        }
                                }
                            } else { spendActionButton }
                            if canRetryReview {
                                Button("Retry") { retryReview() }
                                    .buttonStyle(.bordered).tint(.secondary)
                                    .disabled(isWorking || reviewCoordinator.isPreparing)
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
                if let errorMessage {
                    Section { Text(errorMessage).font(.footnote).foregroundStyle(.red) }
                }
            }
        }
        .listSectionSpacing(12)
        .navigationTitle("Review Withdrawal")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showingM5Signing) {
            if let session = hardwareSession, let generation = hardwareSessionGeneration {
                VerifiedSigningPreparationView(review: session.review, protectedVaultMode: true,
                    protectedVaultApprovedSpend: true, vaultSigningNetwork: session.network,
                    onVaultBroadcastWithAuthentication: { signed in
                        guard transactionID == nil, let preparedSpend else { throw KasSignerEngine.EngineError.javascript("The withdrawal changed. Review it again.") }
                        try requireCurrentReview(preparedSpend.selection, generation: generation)
                        await broadcastPreparedSpend(signedPSKB: signed)
                        guard let transactionID else {
                            throw KasSignerEngine.EngineError.javascript(errorMessage ?? "The withdrawal could not be broadcast. Review it again.")
                        }
                        return transactionID
                    },
                    onVaultReviewChecks: { signed in try await verifySignedSpendReview(signed, generation: generation) },
                    vaultDestinationTitle: path == .beginDelay ? "Security-delay Vault" : reviewDestinationTitle,
                    vaultCommittedDestination: path == .beginDelay ? preparedSpend?.destination : nil,
                    onBroadcastComplete: { transactionID in
                        // A submitted delayed withdrawal whose local record failed must
                        // show its receipt and warning, never an unverified delay-progress screen.
                        if let errorMessage { onBroadcast(transactionID, errorMessage, false) }
                    },
                    onComplete: { showingM5Signing = false })
            }
        }
        .alert("Spendable at DAA score", isPresented: $showingDAAThresholdInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The countdown is an estimate. The DAA threshold is enforced by consensus before the withdrawal can be completed.")
        }
        .alert("Lower Network Fee", isPresented: $showingLowerFeeConfirmation) {
            Button("Cancel", role: .cancel) {
                lowerFeeProposal = nil; lowerFeeSelection = nil
                errorMessage = "The lower network fee needs your confirmation before signing. Retry to review it."
            }
            Button("Use Lower Fee") {
                let approved = lowerFeeProposal?.pskb
                let selection = lowerFeeSelection
                lowerFeeProposal = nil; lowerFeeSelection = nil
                guard selection == reviewSelection else { return }
                requestReviewPreparation(force: true, approvedLowerFeePSKB: approved)
            }
        } message: {
            Text("The normal fee target is unavailable. Use \(formatTKAS(lowerFeeProposal?.feeSompi ?? 0)) instead? Confirmation may be delayed, including past the security delay.")
        }
        .task {
            isReviewVisible = true
            await loadReviewIfNeeded()
        }
        .onDisappear {
            isReviewVisible = false
            if !showingM5Signing { invalidateReview() }
        }
        .onChange(of: reviewSelection) { _, selection in
            // Submission consumes the reviewed input. Keep the final review in place
            // under the existing success presentation rather than popping its navigation.
            guard transactionID == nil else { return }
            if !reviewCoordinator.matchesSelection(selection) {
                if transactionID == nil { errorMessage = nil }
                invalidateReview()
            } else if let preparedSpend, preparedSpend.selection != selection {
                discardPreparedReview()
            }
            requestReviewPreparation()
        }
        .onChange(of: selectedPendingID) { _, _ in
            guard !isInitializingReview else { return }
            stageOutputs = []; selectedStageOutpoint = ""; preparedSpend = nil; hardwareSignedSpend = nil
            guard let vault else { return }
            Task {
                await refreshPendingDAAScore(for: vault)
                await refreshStageOutputs(for: vault, path: path)
            }
        }
        .onChange(of: path) { _, newPath in
            guard !isInitializingReview else { return }
            stageOutputs = []; selectedStageOutpoint = ""
            guard let vault else { return }
            Task {
                if newPath == .mature || newPath == .cancel { await refreshPendingDAAScore(for: vault) }
                await refreshStageOutputs(for: vault, path: newPath)
            }
        }
    }

    private var needsWithdrawalDestination: Bool {
        path == .beginDelay && otherAddress.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasVerifiedMaturity: Bool {
        guard let vault else { return false }
        if let pending = selectedPending, let score = pendingCurrentDAA,
           let block = pending.pendingBlockDAAScore,
           CovenantDAAMaturity.pendingIsSpendable(currentDAA: score, blockDAA: block,
                                                 delayDAA: delayDAA(for: vault)) { return true }
        return ProtectedVaultMaturityPresentation.isMature(vault,
            info: protectedVaultStore.refreshState(for: vault.id).lastSuccessfulInfo,
            network: preferences.network.title, nodeLabel: ProtectedVaultNodeLabel.make(preferences: preferences))
    }

    private var withdrawalReviewChecks: [ProtectedVaultSecurityCheck] {
        let passed: Bool? = preparedSpend.map {
            $0.selection == reviewSelection && reviewCoordinator.isCurrent($0.generation)
        } ?? (errorMessage == nil ? nil : false)
        if path == .mature, passed == nil, let pending = selectedPending,
           let vault {
            let info = protectedVaultStore.refreshState(for: vault.id).lastSuccessfulInfo
            if ProtectedVaultMaturityPresentation.isMature(vault, info: info,
                network: preferences.network.title, nodeLabel: ProtectedVaultNodeLabel.make(preferences: preferences)),
               ProtectedVaultMaturityPresentation.hasReview(pending, info: info) {
                return matureProtectedVaultChecks()
            }
        }
        return withdrawalChecks(signed: false, passed: passed)
    }

    private func withdrawalChecks(signed: Bool, passed: Bool?) -> [ProtectedVaultSecurityCheck] {
        [
            .init(title: "Vault input is verified and unspent", passed: passed),
            .init(title: "Destination matches the selected withdrawal path", passed: passed),
            .init(title: "Amount and fee match the decoded transaction", passed: passed),
            .init(title: "Covenant matches saved vault rules", passed: passed),
            .init(title: signed ? "Withdrawal signature verified" : "Covenant and fee policy verified", passed: passed),
            .init(title: path == .mature ? "Security delay has matured"
                : (path == .beginDelay ? "Pending destination and security-delay exits verified" : "Withdrawal path is permitted by the covenant"), passed: passed)
        ]
    }

    @MainActor private func verifyWithdrawalRules(_ vault: ProtectedVault) async throws {
        guard let owner = walletStore.profiles.first(where: { $0.id == vault.profileID }),
              let index = vault.ownerDerivationIndex, let recovery = vault.recoveryAddress,
              let recoveryPath = vault.recoveryPath else { throw KasSignerEngine.EngineError.javascript("The withdrawal changed. Review it again.") }
        let derived = try await engine.deriveProtectedVault(profile: owner, receiveIndex: index,
            approvedAddresses: vault.approvedAddresses, recoveryAddress: recovery,
            emergencyAnytime: recoveryPath == .emergencyAnytime,
            delayDAA: try engine.protectedVaultDelayDAA(vault), scriptVersion: vault.effectiveScriptVersion)
        guard derived.ownerPublicKey.caseInsensitiveCompare(vault.ownerPublicKey ?? "") == .orderedSame,
              derived.redeemScriptHex.caseInsensitiveCompare(vault.redeemScriptHex ?? "") == .orderedSame,
              derived.vaultAddress.caseInsensitiveCompare(vault.vaultAddress ?? "") == .orderedSame else {
            throw KasSignerEngine.EngineError.javascript("The saved vault rules changed. Review the withdrawal again.")
        }
    }

    @MainActor private func verifySignedSpendReview(_ signed: String, generation: UUID) async throws -> [ProtectedVaultSecurityCheck] {
        guard let vault, let prepared = preparedSpend, prepared.generation == generation else {
            throw KasSignerEngine.EngineError.javascript("The withdrawal changed. Review it again.")
        }
        try requireCurrentReview(prepared.selection, generation: generation)
        let node = preferences.nodeConfiguration
        let unsigned = try await engine.summarizePSKB(prepared.unsignedPSKB, network: prepared.network)
        let summary = try await engine.summarizePSKB(signed, network: prepared.network)
        try SignedProtectedVaultFundingVerifier.verify(unsigned: unsigned, signed: summary)
        try await engine.verifyProtectedVaultApprovedSignature(signed)
        _ = try await engine.vaultTransactionPolicy(signed)
        try await verifyWithdrawalRules(vault)
        let pending = prepared.pendingID.flatMap { id in activePending.first { $0.id == id } }
        let outputs = try await liveStageOutputs(vault: vault, path: prepared.path, pending: pending, node: node)
        guard let live = outputs.first(where: { VaultLiveOutputVerifier.unchanged($0.utxo, reviewed: prepared.sourceUTXO) })?.utxo else {
            throw KasSignerEngine.EngineError.javascript("The vault output changed. Review the withdrawal again.")
        }
        let currentDAA = prepared.path == .mature ? try await engine.getTestnet10DAAScore(nodeConfiguration: node) : nil
        try ProtectedVaultWithdrawalVerifier.verify(summary: summary, source: live,
            destination: prepared.outputAddress, feeSompi: prepared.feeSompi,
            currentDAA: currentDAA, delayDAA: prepared.path == .mature ? delayDAA(for: vault) : nil)
        if prepared.path == .beginDelay {
            try await engine.validateProtectedVaultPendingExits(signed, vault: vault, destination: prepared.destination, network: prepared.network)
        }
        try requireCurrentReview(prepared.selection, generation: generation)
        return withdrawalChecks(signed: true, passed: true)
    }

    private var reviewDestinationTitle: String {
        switch path {
        case .approved: "Approved Destination"
        case .emergency, .cancel: "Recovery Destination"
        case .mature: "Committed Destination"
        case .beginDelay: "Destination"
        }
    }

    private var reviewDestinationAddress: String? {
        if let preparedSpend { return preparedSpend.destination }
        switch path {
        case .approved: return approvedAddress
        case .emergency, .cancel: return vault?.recoveryAddress
        case .mature: return selectedPending?.destinationAddress
        case .beginDelay: return otherAddress.address.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func formatTKAS(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func shortOutpoint(_ outpoint: String) -> String {
        guard outpoint.count > 20 else { return outpoint }
        return "\(outpoint.prefix(10))…\(outpoint.suffix(8))"
    }

    private func spendPathTitle(_ path: SpendPath) -> String {
        if (vault?.effectiveScriptVersion ?? 2) >= 3 && (path == .emergency || path == .cancel) {
            return "Recover Funds"
        }
        return path.rawValue
    }

    private var reviewSelection: ProtectedVaultWithdrawalReviewSelection? {
        guard !isInitializingReview, transactionID == nil, let vault, let source = selectedStageOutput?.utxo,
              availablePaths.contains(path) else { return nil }
        let pending = (path == .mature || path == .cancel) ? selectedPending : nil
        let destination: String
        switch path {
        case .approved: destination = approvedAddress
        case .beginDelay: destination = otherAddress.address
        case .emergency, .cancel: destination = vault.recoveryAddress ?? ""
        case .mature: destination = pending?.destinationAddress ?? ""
        }
        let ownerIndex = vault.ownerDerivationIndex.map { String($0) } ?? "none"
        var rules: [String] = [vault.profileID.uuidString, vault.redeemScriptHex ?? "", vault.vaultAddress ?? ""]
        rules.append(contentsOf: [vault.recoveryAddress ?? "", vault.ownerPublicKey ?? "", ownerIndex])
        rules.append(contentsOf: [String(vault.maximumFeeSompi), String(vault.effectiveScriptVersion)])
        rules.append(contentsOf: [String(vault.delayDays), String(vault.delayHours), String(vault.delayMinutes)])
        rules.append(contentsOf: vault.approvedAddresses)
        let accounts: [String]
        if path == .emergency || path == .cancel {
            accounts = walletStore.profiles.filter { $0.network == preferences.network.rawValue }.compactMap { profile -> [String]? in
                if let index = profile.receiveAddresses.firstIndex(where: { $0.caseInsensitiveCompare(destination) == .orderedSame }) {
                    return [profile.id.uuidString, profile.kpub, profile.network, "0", String(index)]
                }
                if let index = profile.changeAddresses.firstIndex(where: { $0.caseInsensitiveCompare(destination) == .orderedSame }) {
                    return [profile.id.uuidString, profile.kpub, profile.network, "1", String(index)]
                }
                return nil
            }.first ?? []
        } else if let owner = walletStore.profiles.first(where: { $0.id == vault.profileID }) {
            accounts = [owner.id.uuidString, owner.kpub, owner.network, "0", vault.ownerDerivationIndex.map { String($0) } ?? "none"]
        } else { accounts = [] }
        return .init(vaultID: vault.id, selectedAccountID: walletStore.selectedProfileID,
            context: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            path: path.runtimePath, destination: destination.trimmingCharacters(in: .whitespacesAndNewlines),
            source: source, pendingID: pending?.id, pendingBlockDAA: pending?.pendingBlockDAAScore,
            ruleIdentity: rules, signingIdentity: accounts)
    }

    private var canPrepareReview: Bool {
        guard let selection = reviewSelection, let vault,
              selection.selectedAccountID == vault.profileID,
              !selection.destination.isEmpty, CovenantNetworkPolicy.supports(preferences.network) else { return false }
        if path == .mature {
            guard let pending = selectedPending, pending.pendingBlockDAAScore != nil, pendingCurrentDAA != nil else { return false }
            return remainingDelaySeconds(for: pending, delayDAA: delayDAA(for: vault), at: .now) <= 0
        }
        return true
    }

    private var usesLocalCovenantSigning: Bool {
        guard preferences.network == .testnet10, let preparedSpend,
              let signer = walletStore.profiles.first(where: { $0.id == preparedSpend.signingProfileID }),
              signer.isLocalTestnetWallet,
              let selected = walletStore.selectedProfile else { return false }
        return selected.isLocalTestnetWallet
    }

    private var showsLocalBroadcastAction: Bool {
        guard preferences.network == .testnet10,
              let vault, walletStore.selectedProfileID == vault.profileID,
              walletStore.selectedProfile?.isLocalTestnetWallet == true else { return false }
        if preparedSpend != nil { return usesLocalCovenantSigning }
        // Recovery can use a different account. Wait for its signer to be resolved.
        return path != .emergency && path != .cancel
    }

    @ViewBuilder
    private var spendActionButton: some View {
        if showsLocalBroadcastAction {
            Button { Task { await broadcastPreparedSpend() } } label: {
                BroadcastTransactionLabel(isBusy: isWorking)
            }
            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
            .disabled(!usesLocalCovenantSigning || !canPrepareReview || isWorking || reviewCoordinator.isPreparing)
        } else {
            Button { Task { await prepareHardwareSigning() } } label: {
                Group {
                    if isWorking || reviewCoordinator.isPreparing { ProgressView() }
                    else { Text("Sign Transaction") }
                }
                .frame(maxWidth: .infinity)
            }
            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
            .disabled(preparedSpend == nil || !canPrepareReview || isWorking || reviewCoordinator.isPreparing)
        }
    }

    @MainActor private func invalidateReview() {
        reviewCoordinator.cancel()
        discardPreparedReview()
    }

    @MainActor private func discardPreparedReview() {
        preparedSpend = nil; hardwareSignedSpend = nil; hardwareSession = nil; hardwareSessionGeneration = nil
        showingM5Signing = false
        lowerFeeProposal = nil; lowerFeeSelection = nil; showingLowerFeeConfirmation = false
    }

    @MainActor private func requestReviewPreparation(force: Bool = false, approvedLowerFeePSKB: String? = nil) {
        guard isReviewVisible, !showingM5Signing, !isPreparingHardware, !isBroadcastingPrepared, hardwareSignedSpend == nil,
              force || !showingLowerFeeConfirmation,
              canPrepareReview, let selection = reviewSelection else { return }
        if !force, let preparedSpend, preparedSpend.selection == selection,
           reviewCoordinator.isCurrent(preparedSpend.generation) { return }
        if !force, reviewCoordinator.matchesSelection(selection), reviewCoordinator.isPreparing { return }
        discardPreparedReview()
        reviewCoordinator.submit(selection, force: force) { generation in
            await prepareSpend(selection: selection, generation: generation, approvedLowerFeePSKB: approvedLowerFeePSKB)
            return preparedSpend?.generation == generation
        }
    }

    private var canRetryReview: Bool {
        guard preparedSpend == nil, !isInitializingReview else { return false }
        return errorMessage != nil || selectedStageOutput == nil
            || (path == .mature && (selectedPending?.pendingBlockDAAScore == nil || pendingCurrentDAA == nil))
    }

    @MainActor private func loadReviewIfNeeded() async {
        if initialLoadTask == nil {
            initialLoadTask = Task { @MainActor in await initializeReview() }
        }
        await initialLoadTask?.value
        guard !Task.isCancelled else { return }
        requestReviewPreparation()
    }

    @MainActor private func retryReview() {
        guard !isInitializingReview, !isWorking, !reviewCoordinator.isPreparing else { return }
        if canPrepareReview { requestReviewPreparation(force: true) }
        else {
            invalidateReview()
            errorMessage = nil
            isInitializingReview = true
            initialLoadTask = nil
            Task { @MainActor in await loadReviewIfNeeded() }
        }
    }

    @MainActor private func initializeReview() async {
        defer { isInitializingReview = false }
        if let vault {
            if !vault.approvedAddresses.contains(approvedAddress) { approvedAddress = vault.approvedAddresses.first ?? "" }
            if vault.status == .pendingWithdrawal {
                if !didInitializePendingSpendPath { path = .mature; didInitializePendingSpendPath = true }
                await refreshPendingDAAScore(for: vault)
            }
            await refreshStageOutputs(for: vault, path: path, preservingSelection: true)
        }
        if let estimate = try? await engine.getFeeEstimate(nodeConfiguration: preferences.nodeConfiguration) {
            feeSompi = min(vault?.maximumFeeSompi ?? 10_000_000, max(500_000, estimate.suggestedFee))
        }
    }

    @MainActor private func requireCurrentReview(_ selection: ProtectedVaultWithdrawalReviewSelection, generation: UUID) throws {
        try Task.checkCancellation()
        guard reviewCoordinator.isCurrent(generation), reviewSelection == selection,
              let vault, walletStore.selectedProfileID == vault.profileID else { throw CancellationError() }
    }

    private func transactionSummaryTitle(for path: SpendPath) -> String {
        switch path {
        case .approved: "Single transaction · Approved destination"
        case .beginDelay: "1 of 2 · Start security delay"
        case .mature: "2 of 2 · Complete withdrawal"
        case .emergency: (vault?.effectiveScriptVersion ?? 2) >= 3 ? "Single transaction · Recovery" : "Single transaction · Emergency recovery"
        case .cancel: (vault?.effectiveScriptVersion ?? 2) >= 3 ? "Single transaction · Recovery" : "Single transaction · Cancel delayed withdrawal"
        }
    }

    private func delayDAA(for vault: ProtectedVault) -> UInt64 {
        let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
        return UInt64(max(0, minutes)) * 600
    }

    private func remainingDelayText(
        for pending: ProtectedVault.PendingWithdrawal,
        delayDAA: UInt64,
        at date: Date
    ) -> String {
        let remaining = Int(remainingDelaySeconds(for: pending, delayDAA: delayDAA, at: date).rounded(.up))
        let days = remaining / 86_400
        let hours = (remaining % 86_400) / 3_600
        let minutes = (remaining % 3_600) / 60
        let seconds = remaining % 60
        if days > 0 { return "\(days)d \(hours)h \(minutes)m \(seconds)s" }
        if hours > 0 { return "\(hours)h \(minutes)m \(seconds)s" }
        return "\(minutes)m \(seconds)s"
    }

    private func remainingDelaySeconds(
        for pending: ProtectedVault.PendingWithdrawal,
        delayDAA: UInt64,
        at date: Date
    ) -> TimeInterval {
        if let current = pendingCurrentDAA, let block = pending.pendingBlockDAAScore, let observed = pendingDAAObservedAt {
            guard let threshold = CovenantDAAMaturity.pendingThreshold(blockDAA: block, delayDAA: delayDAA) else {
                return TimeInterval(delayDAA) / 10
            }
            let scores = threshold > current ? threshold - current : 0
            return max(0, TimeInterval(scores) / 10 - max(0, date.timeIntervalSince(observed)))
        }
        let estimatedDelaySeconds = TimeInterval(delayDAA / 10)
        return max(0, pending.createdAt.addingTimeInterval(estimatedDelaySeconds).timeIntervalSince(date))
    }

    @MainActor
    private func liveStageOutputs(vault: ProtectedVault, path: SpendPath,
                                  pending: ProtectedVault.PendingWithdrawal?, node: [String: Any]) async throws -> [ProtectedVaultStageOutput] {
        let network = preferences.network
        let isPending = path == .mature || path == .cancel
        let address = isPending ? pending?.pendingAddress : vault.vaultAddress
        guard let address, address.hasPrefix(network.addressPrefix), let root = vault.redeemScriptHex else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        let redeem: String
        if isPending {
            guard let pending else { throw ExternalVaultDiscoveryError.missingPendingOutput }
            let descriptor = try await engine.deriveProtectedVaultPendingWithRecovery(vault: vault, destination: pending.destinationAddress)
            guard descriptor.pendingAddress.caseInsensitiveCompare(address) == .orderedSame else { throw ExternalVaultDiscoveryError.incompleteHistory }
            redeem = descriptor.redeemScriptHex
        } else { redeem = root }
        let script = try await engine.vaultLiveOutputScript(redeem: redeem, address: address, network: network)
        let live = try await engine.syncAddress(address, nodeConfiguration: node)
        guard preferences.network == network,
              NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: node) else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
        let relevant = isPending ? live.utxos.filter { pending?.matches($0) == true } : live.utxos
        let verified = try VaultLiveOutputVerifier.verified(relevant, script: script)
        let ids = Set(verified.map { $0.id.lowercased() })
        let classified = ProtectedVaultStageOutput.classify(relevant)
        guard classified.filter({ $0.isCovenantTagged && $0.utxo.amount > 0 }).allSatisfy({ ids.contains($0.id) }) else {
            throw KasSignerEngine.EngineError.javascript("The live vault output does not match its saved rules.")
        }
        return classified
    }

    @MainActor
    private func refreshStageOutputs(for vault: ProtectedVault, path: SpendPath, preservingSelection: Bool = false) async {
        guard vault.vaultAddress?.hasPrefix(preferences.network.addressPrefix) == true else { return }
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        let previousSelection = preservingSelection ? selectedStageOutpoint : ""
        stageOutputs = []; selectedStageOutpoint = ""
        let pending = selectedPending
        let sourceAddress = (path == .mature || path == .cancel)
            ? pending?.pendingAddress
            : vault.vaultAddress
        guard let sourceAddress, sourceAddress.hasPrefix(preferences.network.addressPrefix) else { return }
        do {
            let outputs = try await liveStageOutputs(vault: vault, path: path, pending: pending, node: preferences.nodeConfiguration)
            guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration), self.path == path, selectedPending?.id == pending?.id else { return }
            stageOutputs = outputs
            let candidates = outputs.filter { $0.canCoverFee(1) }
            if candidates.count == 1 {
                selectedStageOutpoint = candidates[0].id
            } else if candidates.contains(where: { $0.id == previousSelection }) {
                selectedStageOutpoint = previousSelection
            }
        } catch {
            guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration), self.path == path else { return }
            errorMessage = "Could not verify a live vault output. Refresh and try again."
        }
    }

    @MainActor
    private func refreshPendingDAAScore(for vault: ProtectedVault) async {
        guard vault.vaultAddress?.hasPrefix(preferences.network.addressPrefix) == true,
              vault.status == .pendingWithdrawal,
              let pending = selectedPending else { return }
        pendingCurrentDAA = nil; pendingDAAObservedAt = nil
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        let nodeConfiguration = preferences.nodeConfiguration
        do {
            let score = try await engine.getTestnet10DAAScore(nodeConfiguration: nodeConfiguration)
            let result = try await engine.syncAddress(
                pending.pendingAddress,
                nodeConfiguration: nodeConfiguration
            )
            guard let utxo = ProtectedVaultStageOutput.classify(result.utxos)
                .filter({ $0.isCovenantTagged })
                .map(\.utxo)
                .sorted(by: { $0.id < $1.id })
                .first(where: { pending.matches($0) }) else { return }
            guard context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else { return }
            pendingCurrentDAA = score; pendingDAAObservedAt = .now
            protectedVaultStore.recordPendingWithdrawal(
                id: vault.id,
                destination: pending.destinationAddress,
                pendingAddress: pending.pendingAddress,
                transactionID: pending.transactionID,
                pendingBalanceSompi: utxo.amount,
                pendingBlockDAAScore: utxo.blockDAAScore, covenantID: utxo.covenantID
            )
        } catch {
            // Retry the node lookup the next time this screen is opened.
        }
    }

    private func estimatedAmountText(for vault: ProtectedVault) -> String {
        let balanceSompi = selectedStageOutput?.utxo.amount
            ?? vault.lockedSompi
            ?? NSDecimalNumber(decimal: vault.amount * Decimal(100_000_000)).uint64Value
        return formatTKAS(balanceSompi > feeSompi ? balanceSompi - feeSompi : 0)
    }

    @MainActor
    private func prepareSpend(selection: ProtectedVaultWithdrawalReviewSelection, generation: UUID,
                              approvedLowerFeePSKB: String? = nil) async {
        guard reviewCoordinator.isCurrent(generation), reviewSelection == selection,
              !isWorking, CovenantNetworkPolicy.supports(preferences.network),
              let vault, availablePaths.contains(path),
              walletStore.profiles.contains(where: { $0.id == vault.profileID && $0.network == preferences.network.rawValue }) else { return }
        isWorking = true
        errorMessage = nil
        hardwareSignedSpend = nil
        hardwareSession = nil; hardwareSessionGeneration = nil
        defer { isWorking = false }
        do {
            try requireCurrentReview(selection, generation: generation)
            let network = preferences.network
            let path = self.path
            let nodeConfiguration = preferences.nodeConfiguration
            let isPending = path == .mature || path == .cancel
            let pending = isPending ? selectedPending : nil
            let destination = selection.destination
            let validation = try await engine.validateAddress(destination)
            try requireCurrentReview(selection, generation: generation)
            guard validation.valid, validation.network == preferences.network.rawValue else {
                throw KasSignerEngine.EngineError.javascript("Enter a valid \(preferences.network.title) destination.")
            }
            let sourceAddress = isPending ? pending?.pendingAddress : vault.vaultAddress
            guard let sourceAddress else { throw KasSignerEngine.EngineError.invalidResponse }
            try await verifyWithdrawalRules(vault)
            try requireCurrentReview(selection, generation: generation)
            let outputs = try await liveStageOutputs(vault: vault, path: path, pending: pending, node: nodeConfiguration)
            try requireCurrentReview(selection, generation: generation)
            stageOutputs = outputs
            let candidates = outputs.filter { $0.canCoverFee(1) }
            if candidates.count == 1 {
                selectedStageOutpoint = candidates[0].id
            }
            guard let utxo = candidates.first(where: { $0.id == selectedStageOutpoint })?.utxo else {
                if candidates.isEmpty {
                    throw KasSignerEngine.EngineError.javascript("No covenant-tagged vault output with enough balance to cover the fee is available at this stage.")
                }
                throw KasSignerEngine.EngineError.javascript("Select the covenant-tagged vault output to spend.")
            }
            try requireCurrentReview(selection, generation: generation)
            if path == .mature {
                let score = try await engine.getTestnet10DAAScore(nodeConfiguration: nodeConfiguration)
                try requireCurrentReview(selection, generation: generation)
                pendingCurrentDAA = score; pendingDAAObservedAt = .now
                guard CovenantDAAMaturity.pendingIsSpendable(currentDAA: score, blockDAA: utxo.blockDAAScore, delayDAA: delayDAA(for: vault)) else {
                    throw KasSignerEngine.EngineError.javascript("The security delay is still active on the node.")
                }
            }
            let pendingDescriptor = path == .beginDelay
                ? try await engine.deriveProtectedVaultPendingWithRecovery(vault: vault, destination: destination)
                : nil
            try requireCurrentReview(selection, generation: generation)
            let estimate = try? await engine.getFeeEstimate(nodeConfiguration: nodeConfiguration)
            try requireCurrentReview(selection, generation: generation)
            let prepared = try await engine.prepareVaultTransactionWithFeeOption(rate: estimate?.normalSompiPerGram, maximumFee: vault.maximumFeeSompi) { fee in
                if isPending {
                    return try await engine.buildProtectedVaultV2PendingSpendPSKB(
                        utxo: utxo, vault: vault, committedDestination: pending!.destinationAddress,
                        path: path.runtimePath, feeSompi: fee)
                }
                return try await engine.buildProtectedVaultV2SpendPSKB(
                    utxo: utxo, vault: vault, destination: destination,
                    path: path.runtimePath, feeSompi: fee)
            }
            try requireCurrentReview(selection, generation: generation)
            if prepared.requiresLowerFeeConfirmation && prepared.pskb != approvedLowerFeePSKB {
                lowerFeeProposal = prepared
                lowerFeeSelection = selection
                showingLowerFeeConfirmation = true
                return
            }
            let pskb = prepared.pskb
            _ = try await engine.vaultTransactionPolicy(pskb)
            try requireCurrentReview(selection, generation: generation)
            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)
            try requireCurrentReview(selection, generation: generation)
            let expectedOutput = pendingDescriptor?.pendingAddress ?? destination
            try ProtectedVaultWithdrawalVerifier.verify(summary: summary, source: utxo,
                destination: expectedOutput, feeSompi: prepared.feeSompi,
                currentDAA: pendingCurrentDAA, delayDAA: path == .mature ? delayDAA(for: vault) : nil)
            if path == .beginDelay {
                try await engine.validateProtectedVaultPendingExits(pskb, vault: vault, destination: destination, network: network)
            }
            let recoverySigner = path == .emergency || path == .cancel
            let signingProfile: WalletProfile
            let chain: Int
            let index: Int
            if recoverySigner {
                guard let match = walletStore.profiles
                    .filter({ $0.network == preferences.network.rawValue })
                    .compactMap({ profile -> (WalletProfile, Int, Int)? in
                        if let index = profile.receiveAddresses.firstIndex(where: { $0.caseInsensitiveCompare(destination) == .orderedSame }) { return (profile, 0, index) }
                        if let index = profile.changeAddresses.firstIndex(where: { $0.caseInsensitiveCompare(destination) == .orderedSame }) { return (profile, 1, index) }
                        return nil
                    }).first else {
                    throw KasSignerEngine.EngineError.javascript("Import the recovery account and derive this address before signing.")
                }
                (signingProfile, chain, index) = match
            } else {
                guard let profile = walletStore.profiles.first(where: { $0.id == vault.profileID }),
                      let ownerIndex = vault.ownerDerivationIndex else {
                    throw KasSignerEngine.EngineError.invalidResponse
                }
                signingProfile = profile; chain = 0; index = ownerIndex
            }
            guard let signingChain = UInt32(exactly: chain), let signingIndex = UInt32(exactly: index),
                  signingChain <= 1, signingIndex < 0x8000_0000 else {
                throw KasSignerEngine.EngineError.javascript("Invalid vault signing path.")
            }
            try requireCurrentReview(selection, generation: generation)
            guard self.path == path, (isPending ? selectedPending?.id : nil) == pending?.id,
                  preferences.network == network,
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
            feeSompi = prepared.feeSompi
            preparedSpend = PreparedSpend(
                selection: selection, generation: generation, unsignedPSKB: pskb, signingProfileID: signingProfile.id, signingChain: signingChain,
                signingIndex: signingIndex, path: path, destination: destination,
                outputAddress: expectedOutput,
                amountSompi: utxo.amount - prepared.feeSompi,
                feeSompi: prepared.feeSompi,
                sourceAddress: sourceAddress, sourceOutpoint: utxo.id, sourceUTXO: utxo, network: network,
                pendingDescriptor: pendingDescriptor, pendingID: pending?.id
            )
            if path == .mature, let pending, let score = pendingCurrentDAA {
                protectedVaultStore.recordMatureReview(vaultID: vault.id, pendingID: pending.id,
                    output: utxo, currentDAA: score, preferences: preferences)
            }
        } catch {
            if !(error is CancellationError), reviewCoordinator.isCurrent(generation), reviewSelection == selection {
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor private func recordReviewIntent(_ prepared: PreparedSpend) {
        if prepared.path == .mature, let pendingID = prepared.pendingID, let vault {
            protectedVaultStore.setCompletionReviewRequested(id: vault.id, pendingID: pendingID, requested: true)
        }
    }

    @MainActor
    private func prepareHardwareSigning() async {
        guard !isWorking, let preparedSpend, preparedSpend.selection == reviewSelection,
              reviewCoordinator.isCurrent(preparedSpend.generation) else { return }
        recordReviewIntent(preparedSpend)
        if hardwareSession != nil, hardwareSessionGeneration == preparedSpend.generation {
            showingM5Signing = true
            return
        }
        isWorking = true; isPreparingHardware = true; errorMessage = nil
        defer {
            isWorking = false; isPreparingHardware = false
            if self.preparedSpend == nil { requestReviewPreparation() }
        }
        do {
            guard let vault,
                  let profile = walletStore.profiles.first(where: { $0.id == preparedSpend.signingProfileID }),
                  profile.network == preferences.network.rawValue else {
                throw KasSignerEngine.EngineError.javascript("The signing account is unavailable. Import it again.")
            }
            hardwareSignedSpend = nil
            let session = try await VaultHardwareSigningSession.prepare(
                originalPSKB: preparedSpend.unsignedPSKB, ownerProfileID: vault.profileID,
                signingKpub: profile.kpub, chain: preparedSpend.signingChain, index: preparedSpend.signingIndex,
                network: preferences.network, engine: engine)
            try requireCurrentReview(preparedSpend.selection, generation: preparedSpend.generation)
            hardwareSession = session
            hardwareSessionGeneration = preparedSpend.generation
            showingM5Signing = true
        } catch {
            if !(error is CancellationError), reviewCoordinator.isCurrent(preparedSpend.generation) {
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    private func broadcastPreparedSpend(signedPSKB: String? = nil) async {
        guard !isWorking, CovenantNetworkPolicy.supports(preferences.network),
              let vault, let preparedSpend, preparedSpend.selection == reviewSelection,
              reviewCoordinator.isCurrent(preparedSpend.generation), preferences.network == preparedSpend.network,
              walletStore.profiles.contains(where: { $0.id == vault.profileID && $0.network == preparedSpend.network.rawValue }) else { return }
        recordReviewIntent(preparedSpend)
        isWorking = true; isBroadcastingPrepared = true
        errorMessage = nil
        defer {
            isWorking = false; isBroadcastingPrepared = false
            if self.preparedSpend == nil && transactionID == nil { requestReviewPreparation() }
        }
        do {
            let nodeConfiguration = preferences.nodeConfiguration
            let latest = try await engine.syncAddress(
                preparedSpend.sourceAddress,
                nodeConfiguration: nodeConfiguration
            )
            try requireCurrentReview(preparedSpend.selection, generation: preparedSpend.generation)
            guard let sourceUTXO = latest.utxos.first(where: {
                VaultLiveOutputVerifier.unchanged($0, reviewed: preparedSpend.sourceUTXO)
            }) else {
                self.preparedSpend = nil
                hardwareSignedSpend = nil
                stageOutputs = ProtectedVaultStageOutput.classify(latest.utxos)
                throw KasSignerEngine.EngineError.javascript(
                    "The vault output changed since review. Review the withdrawal again."
                )
            }
            let isAuthorized = await appLockService.authorizeTransactionBroadcast()
            guard isAuthorized else {
                errorMessage = appLockService.authenticationError.map {
                    "Authentication failed: \($0)"
                } ?? "Authentication is required to broadcast this transaction."
                return
            }
            try requireCurrentReview(preparedSpend.selection, generation: preparedSpend.generation)
            guard preferences.network == preparedSpend.network,
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
            if preparedSpend.path == .mature {
                let score = try await engine.getTestnet10DAAScore(nodeConfiguration: nodeConfiguration)
                guard CovenantDAAMaturity.pendingIsSpendable(currentDAA: score, blockDAA: sourceUTXO.blockDAAScore, delayDAA: delayDAA(for: vault)) else {
                    throw KasSignerEngine.EngineError.javascript("The security delay is still active on the node.")
                }
            }
            let signed: String
            if let signedPSKB {
                signed = signedPSKB
            } else if let hardwareSignedSpend {
                guard hardwareSignedSpend.original == preparedSpend.unsignedPSKB else {
                    throw KasSignerEngine.EngineError.javascript("The withdrawal changed. Sign it again.")
                }
                signed = hardwareSignedSpend.signed
            } else {
                guard usesLocalCovenantSigning else {
                    throw KasSignerEngine.EngineError.javascript("Sign this transaction with M5.")
                }
                let mnemonic = try TestnetSeedStore.load(for: preparedSpend.signingProfileID)
                signed = try await engine.signTestnet10VaultV2PSKB(preparedSpend.unsignedPSKB,
                    mnemonic: mnemonic, chain: Int(preparedSpend.signingChain), index: Int(preparedSpend.signingIndex))
            }
            let unsignedSummary = try await engine.summarizePSKB(preparedSpend.unsignedPSKB, network: preferences.network)
            let signedSummary = try await engine.summarizePSKB(signed, network: preferences.network)
            try SignedProtectedVaultFundingVerifier.verify(unsigned: unsignedSummary, signed: signedSummary)
            try await engine.verifyProtectedVaultApprovedSignature(signed)
            _ = try await engine.vaultTransactionPolicy(signed)
            if preparedSpend.path == .beginDelay,
               let pendingDescriptor = preparedSpend.pendingDescriptor {
                protectedVaultStore.rememberPendingDestination(
                    id: vault.id, destination: preparedSpend.destination,
                    pendingAddress: pendingDescriptor.pendingAddress
                )
            }
            try await protectedVaultStore.rememberSignedVaultTransaction(signed, profileID: vault.profileID, engine: engine)
            guard preferences.network == preparedSpend.network,
                  NSDictionary(dictionary: preferences.nodeConfiguration).isEqual(to: nodeConfiguration) else {
                throw ExternalVaultDiscoveryError.changedDuringRefresh
            }
            try CovenantNetworkPolicy.requireCurrentReview(.init(network: preparedSpend.network.rawValue, node: nodeConfiguration),
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: vault.profileID, selectedAccountID: walletStore.selectedProfileID)
            try requireCurrentReview(preparedSpend.selection, generation: preparedSpend.generation)
            let txid = try await engine.broadcastSignedPSKB(
                signed,
                nodeConfiguration: nodeConfiguration
            )
            stageOutputs = []; selectedStageOutpoint = ""
            let walletRecorded = walletStore.recordBroadcastedTransaction(
                profileID: vault.profileID,
                transactionID: txid,
                destination: preparedSpend.outputAddress,
                amountSompi: preparedSpend.amountSompi,
                feeSompi: preparedSpend.feeSompi
            )
            let vaultRecorded: Bool
            if preparedSpend.path == .beginDelay,
               let pendingDescriptor = preparedSpend.pendingDescriptor {
                vaultRecorded = protectedVaultStore.recordPendingWithdrawal(
                    id: vault.id, destination: preparedSpend.destination,
                    pendingAddress: pendingDescriptor.pendingAddress, transactionID: txid,
                    pendingBalanceSompi: preparedSpend.amountSompi,
                    covenantID: signedSummary.outputs?.first?.covenantID,
                    remainingFundingUTXOs: latest.utxos.filter { $0.id != preparedSpend.sourceOutpoint },
                    sourceOutpoint: preparedSpend.sourceOutpoint
                )
            } else if let pendingID = preparedSpend.pendingID {
                vaultRecorded = protectedVaultStore.completePendingWithdrawal(
                    id: vault.id,
                    pendingID: pendingID,
                    transactionID: txid,
                    outcome: preparedSpend.path == .cancel ? .recovery : .delayCompleted
                )
            } else {
                vaultRecorded = protectedVaultStore.recordApprovedSpend(id: vault.id, transactionID: txid,
                    remainingFundingUTXOs: latest.utxos.filter { $0.id != preparedSpend.sourceOutpoint },
                    sourceOutpoint: preparedSpend.sourceOutpoint, recovery: preparedSpend.path == .emergency)
            }
            let verificationContext = VaultRefreshCoordinator.Context(network: preparedSpend.network.rawValue, node: nodeConfiguration)
            let verificationToken = vaultRecorded ? protectedVaultStore.beginPostBroadcastVerification(id: vault.id) : nil
            transactionID = txid
            self.preparedSpend = nil
            hardwareSignedSpend = nil
            let warning = (!walletRecorded || !vaultRecorded)
                ? "The transaction was broadcast, but its local record could not be saved. Refresh the wallet and check the transaction ID before sending again."
                : nil
            if preparedSpend.path == .beginDelay && !vaultRecorded {
                errorMessage = "The security-delay transaction was broadcast with ID \(txid), but its local vault record could not be saved. Refresh the vault before taking another action."
            } else {
                onBroadcast(txid, warning, preparedSpend.path == .beginDelay)
            }
            Task {
                await syncService.refreshAfterBroadcast(
                    profileID: vault.profileID,
                    walletStore: walletStore,
                    protectedVaultStore: protectedVaultStore,
                    engine: engine,
                    preferences: preferences
                )
                if let verificationToken {
                    await protectedVaultStore.verifyAfterBroadcast(id: vault.id, token: verificationToken,
                        context: verificationContext, engine: engine, preferences: preferences,
                        isCurrentAccount: { walletStore.selectedProfileID == vault.profileID })
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct ProtectedVaultSendView: View {
    let vault: ProtectedVault

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @State private var isBuilding = false
    @State private var errorMessage: String?
    @State private var signingReview: VerifiedTransactionReview?
    @State private var showingSigning = false
    @State private var selectedApprovedAddress: String
    @State private var stageOutputs: [ProtectedVaultStageOutput] = []
    @State private var selectedStageOutpoint = ""

    private let feeSompi: UInt64 = 1_000_000

    private var spendableStageOutputs: [ProtectedVaultStageOutput] {
        stageOutputs.filter { $0.canCoverFee(feeSompi) }
    }

    private var unsupportedStageOutputs: [ProtectedVaultStageOutput] {
        stageOutputs.filter { !$0.isCovenantTagged }
    }

    init(vault: ProtectedVault) {
        self.vault = vault
        _selectedApprovedAddress = State(initialValue: vault.approvedAddresses.first ?? "")
    }

    var body: some View {
        Form {
            Section("Available in Vault") {
                LabeledContent("Locked Balance", value: "\(KasAmountFormat.decimal(vault.lockedAmount ?? vault.amount)) \(preferences.network.currencySymbol)")
                LabeledContent("Unspent Outputs", value: "\(vault.fundingOutpoints.count)")
            }
            Section("Spend Paths") {
                Label("Approved destination — available immediately", systemImage: "checkmark.shield")
                Label("Other destinations — not enabled yet", systemImage: "clock.badge.exclamationmark")
            }
            Section("Approved Destination") {
                Picker("Destination", selection: $selectedApprovedAddress) {
                    ForEach(vault.approvedAddresses, id: \.self) { address in
                        Text(address).tag(address)
                    }
                }
                .pickerStyle(.navigationLink)
                LabeledContent("Network Fee", value: formatKas(feeSompi))
                if spendableStageOutputs.count > 1 {
                    Picker("Covenant Output", selection: $selectedStageOutpoint) {
                        Text("Select an output").tag("")
                        ForEach(spendableStageOutputs) { output in
                            Text("\(formatKas(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))")
                                .tag(output.id)
                        }
                    }
                    .pickerStyle(.navigationLink)
                } else if let output = spendableStageOutputs.first {
                    LabeledContent("Covenant Output", value: "\(formatKas(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))")
                } else {
                    Text("No covenant-tagged vault output is currently available.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("This sends the vault's entire balance, minus the fee, to the selected approved address.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !unsupportedStageOutputs.isEmpty {
                Section("Unsupported Deposits") {
                    Text("These deposits are not covenant-tagged and cannot be spent through this vault flow. They are excluded from the output choices above.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    ForEach(unsupportedStageOutputs) { output in
                        LabeledContent(
                            "\(formatKas(output.utxo.amount)) · \(shortOutpoint(output.utxo.id))",
                            value: "Unsupported"
                        )
                    }
                }
            }
            Section {
                Button {
                    Task { await buildApprovedSpend() }
                } label: {
                    if isBuilding {
                        ProgressView().frame(maxWidth: .infinity)
                    } else {
                        Text("Send to Approved Destination").frame(maxWidth: .infinity)
                    }
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .controlSize(.large)
                .disabled(isBuilding
                    || !vault.approvedAddresses.contains(selectedApprovedAddress)
                    || spendableStageOutputs.isEmpty
                    || (spendableStageOutputs.count > 1 && selectedStageOutpoint.isEmpty))
            }
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            if let errorMessage {
                Section {
                    Text(errorMessage).font(.footnote).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("Spend from Vault")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshStageOutputs() }
        .navigationDestination(isPresented: $showingSigning) {
            if let signingReview {
                VerifiedSigningPreparationView(
                    review: signingReview,
                    protectedVaultMode: true,
                    protectedVaultApprovedSpend: true,
                    onBroadcastComplete: { transactionID in
                        protectedVaultStore.recordApprovedSpend(
                            id: vault.id,
                            transactionID: transactionID
                        )
                    },
                    onComplete: { showingSigning = false }
                )
            }
        }
    }

    @MainActor
    private func refreshStageOutputs() async {
        guard let address = vault.vaultAddress else { return }
        do {
            let sync = try await engine.syncAddress(
                address,
                nodeConfiguration: preferences.nodeConfiguration
            )
            stageOutputs = ProtectedVaultStageOutput.classify(sync.utxos)
            let candidates = stageOutputs.filter { $0.canCoverFee(feeSompi) }
            if candidates.count == 1 {
                selectedStageOutpoint = candidates[0].id
            } else if !candidates.contains(where: { $0.id == selectedStageOutpoint }) {
                selectedStageOutpoint = ""
            }
        } catch {
            // The send action will retry the on-chain lookup.
        }
    }

    @MainActor
    private func buildApprovedSpend() async {
        guard !isBuilding, let redeem = vault.redeemScriptHex,
              vault.approvedAddresses.contains(selectedApprovedAddress) else { return }
        isBuilding = true
        errorMessage = nil
        defer { isBuilding = false }
        do {
            guard let address = vault.vaultAddress else {
                throw KasSignerEngine.EngineError.javascript("Vault address is unavailable.")
            }
            let sync = try await engine.syncAddress(
                address, nodeConfiguration: preferences.nodeConfiguration
            )
            stageOutputs = ProtectedVaultStageOutput.classify(sync.utxos)
            let candidates = stageOutputs.filter { $0.canCoverFee(feeSompi) }
            if candidates.count == 1 {
                selectedStageOutpoint = candidates[0].id
            }
            guard let utxo = candidates.first(where: { $0.id == selectedStageOutpoint })?.utxo,
                  let covenantID = utxo.covenantID else {
                throw KasSignerEngine.EngineError.javascript(
                    candidates.isEmpty
                        ? "No covenant-tagged vault output with enough balance to cover the fee is available."
                        : "Select the covenant-tagged vault output to spend."
                )
            }
            let pskb = try await engine.buildProtectedVaultApprovedSpendPSKB(
                utxo: utxo,
                redeemScriptHex: redeem,
                approvedAddress: selectedApprovedAddress,
                feeSompi: feeSompi
            )
            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)
            let sendAmount = utxo.amount - feeSompi
            guard summary.transactionVersion == 1,
                  summary.inputCount == 1, summary.outputCount == 1,
                  summary.totalInputSompi == utxo.amount,
                  summary.totalOutputSompi == sendAmount,
                  summary.feeSompi == feeSompi,
                  summary.inputs?.first?.txID?.lowercased() == utxo.txID.lowercased(),
                  summary.inputs?.first?.index == utxo.index,
                  summary.outputs?.first?.address?.lowercased() == selectedApprovedAddress.lowercased(),
                  summary.outputs?.first?.amountSompi == sendAmount,
                  summary.outputs?.first?.covenantAuthorizingInput == 0,
                  summary.outputs?.first?.covenantID?.lowercased() == covenantID.lowercased()
            else {
                throw KasSignerEngine.EngineError.javascript(
                    "The unsigned vault spend failed independent content verification."
                )
            }
            let digest = SHA256.hash(data: Data(pskb.utf8)).map { String(format: "%02x", $0) }.joined()
            signingReview = VerifiedTransactionReview(
                profileID: vault.profileID,
                destination: selectedApprovedAddress,
                amountSompi: sendAmount,
                feeSompi: feeSompi,
                changeSompi: 0,
                selectedInputCount: 1,
                selectedOutpoints: [utxo.id],
                unsignedPSKB: pskb,
                verifiedDigest: digest,
                selectedInputsVerified: true,
                destinationVerified: true,
                changeVerified: true,
                feeVerified: true
            )
            showingSigning = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func shortOutpoint(_ outpoint: String) -> String {
        guard outpoint.count > 20 else { return outpoint }
        return "\(outpoint.prefix(10))…\(outpoint.suffix(8))"
    }
}

private struct FundProtectedVaultView: View {
    let vault: ProtectedVault
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]?
    let initialFeeSelection: ProtectedVaultFundingFeeSelection
    let onBroadcast: (String, String?) -> Void

    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 14) {
                    fundingSummaryCard
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))

            NavigationLink {
                if let selectedUTXOs {
                    ReviewVaultFundingView(
                        vault: vault,
                        profile: profile,
                        selectedUTXOs: selectedUTXOs,
                        initialFeeSelection: initialFeeSelection,
                        onBroadcast: onBroadcast
                    )
                } else {
                    VaultFundingUTXOSelectionView(
                        vault: vault,
                        profile: profile,
                        initialFeeSelection: initialFeeSelection,
                        onBroadcast: onBroadcast
                    )
                }
            } label: {
                Text(selectedUTXOs == nil ? "Select Funding UTXOs" : "Review Funding")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .navigationTitle("Fund \(vault.displayName)")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(.systemGroupedBackground))
    }

    private var fundingSummaryCard: some View {
        VStack(spacing: 0) {
            fundingRow("Available Balance", value: availableBalanceText)
            Divider()
            fundingRow("Deposit", value: "\(KasAmountFormat.decimal(vault.amount)) \(preferences.network.currencySymbol)")
        }
        .padding(.horizontal, 16)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var availableBalanceText: String {
        guard let balanceSompi = syncService.snapshot?.balance.totalSompi else {
            return "Unavailable"
        }

        return "\(KasAmountFormat.transaction(balanceSompi)) \(preferences.network.currencySymbol)"
    }

    private func fundingRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.primary)

            Spacer(minLength: 12)

            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 14)
    }
}

private struct VaultFundingUTXOSelectionView: View {
    let vault: ProtectedVault
    let profile: WalletProfile
    let initialFeeSelection: ProtectedVaultFundingFeeSelection
    let onBroadcast: (String, String?) -> Void

    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @State private var showingSelectionLimit = false
    @State private var fundingSelectionSnapshot: [WalletUTXO] = []
    @State private var showingFundingReview = false
    @State private var selectionSession = ProtectedVaultFundingSelectionSession()

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        VStack(spacing: 0) {
            selectionSummary
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .background(Color(.systemGroupedBackground))

            if utxos.isEmpty {
                ContentUnavailableView(
                    "No Spendable UTXOs",
                    systemImage: "square.stack.3d.up.slash"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(utxos) { utxo in
                            fundingUTXOCard(utxo)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 20)
                }
            }

            Button {
                fundingSelectionSnapshot = selectedUTXOs
                showingFundingReview = true
            } label: {
                Text("Review Funding")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
            .disabled(!selectionCoversDeposit)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .navigationTitle("Select UTXOs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !utxos.isEmpty {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Select UTXOs")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        UTXOOutputTypeCaption(utxos: utxos)
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationDestination(isPresented: $showingFundingReview) {
            ReviewVaultFundingView(
                vault: vault,
                profile: profile,
                selectedUTXOs: fundingSelectionSnapshot,
                initialFeeSelection: initialFeeSelection,
                onBroadcast: onBroadcast
            )
        }
        .onAppear {
            coinControlStore.activate(profile: profile)
            guard selectionSession.begin(profileID: profile.id) else { return }
            coinControlStore.clearSelection()
        }
        .alert("Eight-UTXO limit", isPresented: $showingSelectionLimit) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("KasSigner-iOS supports at most 8 selected UTXOs in one funding transaction.")
        }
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

    private var selectedUTXOs: [WalletUTXO] {
        coinControlStore.selectedUTXOs(from: utxos)
    }

    private var maximumSelectableCount: Int {
        min(utxos.count, UTXOCoinControlStore.maximumSelectedUTXOs)
    }

    private var selectedTotalSompi: UInt64? {
        selectedUTXOs.reduce(into: UInt64?.some(0)) { total, utxo in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(utxo.amount)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private var selectedTotalKas: Decimal? {
        selectedTotalSompi.map { Decimal($0) / Decimal(100_000_000) }
    }

    private var selectionCoversDeposit: Bool {
        guard let selectedTotalKas else { return false }
        return selectedTotalKas >= vault.amount
    }

    private var selectionSummary: some View {
        VStack(spacing: 11) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Selected")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("\(selectedUTXOs.count) UTXO\(selectedUTXOs.count == 1 ? "" : "s")")
                        .font(.system(size: 16, weight: .semibold))
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    Text("Input total")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(selectedTotalSompi.map(formatKas) ?? "0 \(preferences.network.currencySymbol)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
            }

            HStack {
                Text("Vault deposit")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(KasAmountFormat.decimal(vault.amount)) \(preferences.network.currencySymbol)")
                    .font(.subheadline.weight(.medium).monospacedDigit())
            }

            HStack(spacing: 10) {
                Button(selectedUTXOs.count == maximumSelectableCount
                    ? "Clear All"
                    : (utxos.count > UTXOCoinControlStore.maximumSelectedUTXOs
                        ? "Select First 8"
                        : "Select All")) {
                    if selectedUTXOs.count == maximumSelectableCount {
                        coinControlStore.clearSelection()
                    } else if coinControlStore.selectAll(utxos) > 0 {
                        showingSelectionLimit = true
                    }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)

                if !selectedUTXOs.isEmpty && selectedUTXOs.count != maximumSelectableCount {
                    Button("Clear") {
                        coinControlStore.clearSelection()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                }

                Spacer()
            }

            if !selectedUTXOs.isEmpty && !selectionCoversDeposit {
                Text("Select enough inputs to cover the vault deposit and your chosen network fee.")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func fundingUTXOCard(_ utxo: WalletUTXO) -> some View {
        let selected = coinControlStore.isSelected(utxo)
        let label = coinControlStore.label(for: utxo)

        return Button {
            if !coinControlStore.toggle(utxo) {
                showingSelectionLimit = true
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    Text(formatKas(utxo.amount))
                        .font(.body.weight(.regular).monospacedDigit())
                        .foregroundStyle(.primary)

                    Spacer()

                    UTXOKYCStatusBadge(status: coinControlStore.kycStatus(for: utxo))
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    Text("Transaction ID")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Text(utxo.txID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Label")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .leading)

                    if !label.isEmpty {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
                    .stroke(selected ? accentColor.opacity(0.78) : Color.primary.opacity(0.05), lineWidth: selected ? 2 : 1)
            }
        }
        .buttonStyle(SubtlePressButtonStyle())
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }
}

private struct ReviewVaultFundingView: View {
    let vault: ProtectedVault
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]
    let initialFeeSelection: ProtectedVaultFundingFeeSelection
    let onDraftBuilt: ((ProtectedVault) -> Bool)?
    let onBroadcast: (String, String?) -> Void

    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @State private var amountText = ""
    @State private var sendMax = false
    @State private var selectedChangeIndex: Int?
    @State private var showingChangePicker = false
    @State private var restoredPreferences = false
    @State private var selectedFee: VaultFundingFeeChoice = .normal
    @State private var customFeeText = ""
    @State private var feeEstimate: FeeEstimate?
    @State private var feeEstimateError: String?
    @State private var isRefreshingFee = false
    @State private var isBuilding = false
    @State private var buildErrorMessage = ""
    @State private var showingBuildError = false
    @State private var verifiedReview: VerifiedVaultFundingReview?

    init(
        vault: ProtectedVault,
        profile: WalletProfile,
        selectedUTXOs: [WalletUTXO],
        initialFeeSelection: ProtectedVaultFundingFeeSelection = ProtectedVaultFundingFeeSelection(),
        onDraftBuilt: ((ProtectedVault) -> Bool)? = nil,
        onBroadcast: @escaping (String, String?) -> Void
    ) {
        self.vault = vault
        self.profile = profile
        self.selectedUTXOs = selectedUTXOs
        self.initialFeeSelection = initialFeeSelection
        self.onDraftBuilt = onDraftBuilt
        self.onBroadcast = onBroadcast
        _selectedFee = State(initialValue: initialFeeSelection.choice)
        _customFeeText = State(initialValue: initialFeeSelection.customFeeText)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 12) {
                    VaultFundingAmountCard(amountText: $amountText, sendMax: $sendMax,
                        selectedInputTotal: selectedInputTotal, feeSompi: requestedFeeSompi,
                        changeSompi: fundingPlan?.changeSompi, minimumAmountSompi: 10_000_000)
                    VaultFundingChangeCard(profile: profile, changeIndex: changeIndex, sendMax: sendMax,
                        showingChangePicker: $showingChangePicker)
                    feeCard
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .disabled(isBuilding)

            Button {
                Task { await buildAndVerifyUnsignedFunding() }
            } label: {
                if isBuilding {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text("Continue")
                        .frame(maxWidth: .infinity)
                }
            }
                .font(.headline)
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .disabled(fundingPlan == nil || isBuilding || vault.vaultAddress == nil)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
        }
        .navigationTitle("Amount & Fee")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(.systemGroupedBackground))
        .alert("Funding PSKB could not be built", isPresented: $showingBuildError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(buildErrorMessage)
        }
        .navigationDestination(item: $verifiedReview) { review in
            VerifiedVaultFundingReviewView(review: review, onBroadcast: onBroadcast)
        }
        .task {
            if !restoredPreferences {
                let saved = protectedVaultStore.setupDraft(id: vault.id)
                let existing = protectedVaultStore.vaults.first { $0.id == vault.id }
                let choices = saved?.fundingPreferences ?? existing?.fundingPreferences
                amountText = choices?.amountText ?? existing.map { KasAmountFormat.input(NSDecimalNumber(decimal: $0.amount * 100_000_000).uint64Value) } ?? ""
                sendMax = choices?.sendMax ?? existing?.usesSendMaxFunding ?? false
                selectedChangeIndex = choices?.changeAddressIndex
                selectedFee = VaultFundingFeeChoice(rawValue: choices?.feeChoiceRawValue ?? saved?.feeChoiceRawValue ?? initialFeeSelection.choice.rawValue) ?? .normal
                customFeeText = choices?.customFeeText ?? saved?.customFeeText ?? initialFeeSelection.customFeeText
                restoredPreferences = true
            }
            _ = await refreshFeeEstimate()
        }
        .sheet(isPresented: $showingChangePicker) {
            CovenantChangeAddressPickerView(profile: profile, selectedIndex: $selectedChangeIndex)
        }
        .onChange(of: amountText) { _, _ in persistFeeSelection() }
        .onChange(of: sendMax) { _, _ in persistFeeSelection() }
        .onChange(of: selectedChangeIndex) { _, _ in persistFeeSelection() }
        .onChange(of: requestedFeeSompi) { _, fee in
            if sendMax, let fee, selectedInputTotal > fee { amountText = KasAmountFormat.input(selectedInputTotal - fee) }
        }
        .onChange(of: selectedFee) { _, choice in
            persistFeeSelection()
            guard profile.network == preferences.network.rawValue,
                  choice == .normal else { return }
            Task { await refreshFeeEstimate() }
        }
        .onChange(of: customFeeText) { _, _ in persistFeeSelection() }
    }

    private var selectedInputTotal: UInt64 {
        selectedUTXOs.reduce(0) { total, input in
            let sum = total.addingReportingOverflow(input.amount)
            return sum.overflow ? UInt64.max : sum.partialValue
        }
    }
    private var changeIndex: Int { selectedChangeIndex ?? profile.nextChangeIndex }
    private var preferencesForFunding: ProtectedVaultFundingPreferences {
        .init(amountText: amountText, sendMax: sendMax, changeAddressIndex: changeIndex,
            feeChoiceRawValue: selectedFee.rawValue, customFeeText: customFeeText)
    }
    private var fundingVault: ProtectedVault {
        var draft = vault
        if let amount = KasAmountFormat.parse(amountText) { draft.amount = Decimal(amount) / 100_000_000 }
        draft.usesSendMaxFunding = sendMax
        draft.fundingPreferences = preferencesForFunding
        return draft
    }
    private func persistFeeSelection() {
        guard restoredPreferences else { return }
        if var draft = protectedVaultStore.setupDraft(id: vault.id) {
            draft.step = .reviewDetails
            draft.feeChoiceRawValue = selectedFee.rawValue
            draft.customFeeText = customFeeText
            draft.fundingPreferences = preferencesForFunding
            protectedVaultStore.saveSetupDraft(draft)
        } else if vault.status == .localDraft {
            _ = protectedVaultStore.updateLocalFundingDraft(fundingVault)
        }
    }
    private var fundingPlan: ProtectedVaultFundingPlan? {
        guard let fee = requestedFeeSompi, selectedInputTotal != UInt64.max,
              sendMax || KasAmountFormat.parse(amountText).map({ $0 >= 10_000_000 }) == true else { return nil }
        guard let plan = try? ProtectedVaultFundingPlan(vault: fundingVault, inputs: selectedUTXOs, feeSompi: fee),
              plan.depositSompi >= 10_000_000 else { return nil }
        return plan
    }

    private var selectedFeeRateSompiPerGram: Double? {
        guard let estimate = feeEstimate else { return nil }
        switch selectedFee {
        case .low: return estimate.lowSompiPerGram
        case .normal: return estimate.normalSompiPerGram
        case .priority: return estimate.prioritySompiPerGram
        case .custom: return nil
        }
    }

    private var feeChoices: [VaultFundingFeeChoice] {
        profile.network == preferences.network.rawValue
            ? [.normal, .custom]
            : VaultFundingFeeChoice.allCases
    }

    @MainActor
    private func buildAndVerifyUnsignedFunding() async {
        let reviewContext = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
        guard !isBuilding else { return }
        isBuilding = true
        defer { isBuilding = false }

        do {
            if selectedFee != .custom, !(await refreshFeeEstimate()) {
                throw VaultFundingBuildError.feeEstimateUnavailable
            }
            guard let initialPlan = fundingPlan,
                  let vaultAddress = vault.vaultAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !vaultAddress.isEmpty
            else {
                throw VaultFundingBuildError.invalidPlan
            }

            guard let activeProfile = walletStore.profiles.first(where: { $0.id == profile.id }) else {
                throw VaultFundingBuildError.walletStateChanged
            }

            let reviewedVault = fundingVault
            let reviewedChangeIndex = changeIndex
            guard activeProfile.changeAddresses.indices.contains(reviewedChangeIndex) else { throw VaultFundingBuildError.walletStateChanged }
            let usesExactFee = selectedFee == .custom
            let prepared = try await engine.prepareVaultFundingTransaction(
                initialFee: initialPlan.feeSompi,
                rate: usesExactFee ? nil : selectedFeeRateSompiPerGram
            ) { fee in
                let pricedPlan = try ProtectedVaultFundingPlan(vault: reviewedVault, inputs: selectedUTXOs, feeSompi: fee)
                return try await engine.buildProtectedVaultFundingPSKB(
                    profile: activeProfile, selectedInputs: selectedUTXOs, vault: reviewedVault,
                    amountSompi: pricedPlan.depositSompi, feeSompi: fee, changeIndex: reviewedChangeIndex, requireRelayFee: false)
            }
            let plan = try ProtectedVaultFundingPlan(vault: reviewedVault, inputs: selectedUTXOs, feeSompi: prepared.feeSompi)
            let pskb = prepared.pskb
            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)
            let expectedChangeAddress = activeProfile.changeAddresses.indices.contains(
                reviewedChangeIndex
            ) ? activeProfile.changeAddresses[reviewedChangeIndex] : nil
            let verified = try ProtectedVaultFundingVerifier.verify(
                summary: summary,
                plan: plan,
                vaultAddress: vaultAddress,
                expectedChangeAddress: expectedChangeAddress,
                requiresExactFee: usesExactFee
            )

            try CovenantNetworkPolicy.requireCurrentReview(reviewContext,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            if verified.changeSompi > 0 {
                guard walletStore.reserveChangeAddress(
                    profileID: activeProfile.id,
                    index: reviewedChangeIndex
                ) else {
                    throw VaultFundingBuildError.walletStateChanged
                }
            }

            let digest = SHA256.hash(data: Data(pskb.utf8)).map {
                String(format: "%02x", $0)
            }.joined()
            var pricedVault = reviewedVault
            pricedVault.amount = Decimal(plan.depositSompi) / 100_000_000
            if let onDraftBuilt {
                guard onDraftBuilt(pricedVault) else { throw VaultFundingBuildError.walletStateChanged }
            } else if vault.status == .localDraft {
                guard protectedVaultStore.updateLocalFundingDraft(pricedVault) else { throw VaultFundingBuildError.walletStateChanged }
            }
            verifiedReview = VerifiedVaultFundingReview(
                profileID: activeProfile.id,
                vaultID: vault.id,
                vaultAddress: vaultAddress,
                covenantScriptHex: vault.redeemScriptHex,
                securityDelay: vault.delaySummary,
                verified: verified,
                unsignedPSKB: pskb,
                digest: digest,
                selectedInputs: selectedUTXOs,
                changeOutputs: verified.changeSompi > 0 ? [PlannedChangeOutput(addressIndex: reviewedChangeIndex,
                    address: activeProfile.changeAddresses[reviewedChangeIndex], amountSompi: verified.changeSompi)] : [],
                context: reviewContext,
                approvedAddresses: vault.approvedAddresses, recoveryAddress: vault.recoveryAddress
            )
        } catch {
            showBuildError(protectedVaultStore.storageError ?? error.localizedDescription)
        }
    }

    private func showBuildError(_ message: String) {
        buildErrorMessage = message
        showingBuildError = true
    }

    @MainActor
    private func refreshFeeEstimate() async -> Bool {
        guard !isRefreshingFee else { return feeEstimate != nil }
        isRefreshingFee = true
        feeEstimate = nil
        defer { isRefreshingFee = false }
        do {
            feeEstimate = try await engine.getFeeEstimate(
                nodeConfiguration: preferences.nodeConfiguration
            )
            feeEstimateError = nil
            return true
        } catch {
            feeEstimate = nil
            feeEstimateError = error.localizedDescription
            return false
        }
    }

    private var inputSompi: UInt64 {
        fundingPlan?.inputTotalSompi ?? selectedUTXOs.reduce(0) { $0 &+ $1.amount }
    }

    private var depositSompi: UInt64 {
        fundingPlan?.depositSompi ?? 0
    }

    private var feeSompi: UInt64 {
        requestedFeeSompi ?? 0
    }

    private var changeSompi: UInt64 {
        fundingPlan?.changeSompi ?? 0
    }

    private var feeCard: some View {
        VaultFundingFeeCard(usesCustomFee: Binding(get: { selectedFee == .custom }, set: { selectedFee = $0 ? .custom : .normal }),
            customFeeText: $customFeeText, feeSompi: requestedFeeSompi, feeError: feeEstimateError)
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private var requestedFeeSompi: UInt64? {
        if selectedFee == .custom {
            return parseKasTextToSompi(customFeeText)
        }

        guard let estimate = feeEstimate,
              estimate.normalSompiPerGram > 0
        else { return nil }

        if profile.network == preferences.network.rawValue {
            return protectedVaultNormalFeeEstimate(
                estimate: estimate,
                inputCount: selectedUTXOs.count
            )
        }

        let rate: Double
        switch selectedFee {
        case .low: rate = estimate.lowSompiPerGram
        case .normal: rate = estimate.normalSompiPerGram
        case .priority: rate = estimate.prioritySompiPerGram
        case .custom: return nil
        }

        let quotedMass = ceil(Double(estimate.suggestedFee) / estimate.normalSompiPerGram)
        let fee = quotedMass * rate
        guard fee.isFinite, fee > 0, fee <= Double(UInt64.max) else { return nil }
        return UInt64(fee)
    }

    private var feeDescription: String {
        guard let requestedFeeSompi else {
            return selectedFee == .custom
                ? "Enter a positive exact fee in \(preferences.network.currencySymbol)."
                : isRefreshingFee
                    ? "Updating live fee estimate…"
                    : feeEstimateError.map { "Fee estimate unavailable: \($0)" }
                        ?? "Waiting for a live fee estimate."
        }
        guard fundingPlan != nil else {
            return "The selected inputs cannot cover the deposit and this fee."
        }
        return "\(selectedFee.title) • \(formatKas(requestedFeeSompi))"
    }

    private func parseKasTextToSompi(_ text: String) -> UInt64? {
        KasAmountFormat.parse(text)
    }
}

private struct VerifiedVaultFundingReview: Identifiable, Hashable {
    let id = UUID()
    let profileID: UUID
    let vaultID: UUID
    let vaultAddress: String
    let covenantScriptHex: String?
    let securityDelay: String
    let depositSompi: UInt64
    let feeSompi: UInt64
    let changeSompi: UInt64
    let inputCount: Int
    let selectedOutpoints: [String]
    let selectedInputsMatchDecodedPSKB: Bool
    let vaultDepositMatches: Bool
    let changeOutputsMatchWallet: Bool
    let feeMatchesInputOutputTotals: Bool
    let unsignedPSKB: String
    let digest: String
    let selectedInputs: [WalletUTXO]
    let changeOutputs: [PlannedChangeOutput]
    let context: VaultRefreshCoordinator.Context?
    let approvedAddresses: [String]
    let recoveryAddress: String?

    init(
        profileID: UUID,
        vaultID: UUID,
        vaultAddress: String,
        covenantScriptHex: String?,
        securityDelay: String,
        verified: VerifiedProtectedVaultFunding,
        unsignedPSKB: String,
        digest: String,
        selectedInputs: [WalletUTXO] = [],
        changeOutputs: [PlannedChangeOutput] = [],
        context: VaultRefreshCoordinator.Context? = nil,
        approvedAddresses: [String] = [], recoveryAddress: String? = nil
    ) {
        self.selectedInputs = selectedInputs
        self.changeOutputs = changeOutputs
        self.context = context
        self.approvedAddresses = approvedAddresses
        self.recoveryAddress = recoveryAddress
        self.profileID = profileID
        self.vaultID = vaultID
        self.vaultAddress = vaultAddress
        self.covenantScriptHex = covenantScriptHex
        self.securityDelay = securityDelay
        depositSompi = verified.depositSompi
        feeSompi = verified.feeSompi
        changeSompi = verified.changeSompi
        inputCount = verified.inputCount
        selectedOutpoints = verified.selectedOutpoints
        selectedInputsMatchDecodedPSKB = verified.selectedInputsMatchDecodedPSKB
        vaultDepositMatches = verified.vaultDepositMatches
        changeOutputsMatchWallet = verified.changeOutputsMatchWallet
        feeMatchesInputOutputTotals = verified.feeMatchesInputOutputTotals
        self.unsignedPSKB = unsignedPSKB
        self.digest = digest
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

}

private struct VerifiedVaultFundingReviewView: View {
    let review: VerifiedVaultFundingReview
    let onBroadcast: (String, String?) -> Void
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var syncService: WalletSyncService
    @State private var isCovenantScriptExpanded = false
    @State private var isAdvancedExpanded = false
    @State private var showingM5Signing = false
    @State private var broadcastWarning: String?
    @State private var isAuthorizingFunding = false
    @State private var isBroadcastingTestnet = false
    @State private var fundingError: String?
    @State private var testnetTransactionID: String?

    var body: some View {
        List {
            Section("Summary") {
                LabeledContent("Selected Inputs", value: "\(review.inputCount)")
                LabeledContent("Vault Deposit", value: formatKas(review.depositSompi))
                LabeledContent("Security Delay", value: review.securityDelay.isEmpty ? "None" : review.securityDelay)
                LabeledContent("Transaction Fee", value: formatKas(review.feeSompi))
                LabeledContent("Wallet Change", value: formatKas(review.changeSompi))
            }

            Section {
                ProtectedVaultAddressDisplayCard(
                    title: "Vault Address",
                    address: review.vaultAddress
                )
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            ForEach(Array(review.approvedAddresses.enumerated()), id: \.offset) { index, address in
                Section {
                    ProtectedVaultAddressDisplayCard(title: "Approved Address \(index + 1)", address: address)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            if let recovery = review.recoveryAddress {
                Section {
                    ProtectedVaultAddressDisplayCard(title: "Recovery Address", address: recovery)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }


            Section {
                Button {
                    isAdvancedExpanded.toggle()
                } label: {
                    HStack {
                        Text("Advanced").foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: isAdvancedExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.tint)
                    }
                }
                .accessibilityValue(isAdvancedExpanded ? "Expanded" : "Collapsed")
            }

            if isAdvancedExpanded {
                if let covenantScriptHex = review.covenantScriptHex, !covenantScriptHex.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Covenant").font(.title3.weight(.semibold))
                            DisclosureGroup("Show Covenant Script", isExpanded: $isCovenantScriptExpanded) {
                                Text(covenantScriptHex)
                                    .font(.caption2.monospaced())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .modifier(AppAddressBubble())
                                    .padding(.top, 8)
                            }
                            Text("This is the vault redeem script, not a private key. It defines the covenant spending rules committed by the vault address.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .modifier(AppCardSurface())
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Unsigned PSKB Fingerprint").font(.title3.weight(.semibold))
                        Text("SHA-256").font(.body)
                        Text(review.digest)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .modifier(AppAddressBubble())
                    }
                    .modifier(AppCardSurface())
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
            }

            Section {
                ProtectedVaultSecurityChecksCard(checks: [
                    ProtectedVaultSecurityCheck(
                        title: "Selected inputs match the decoded PSKB",
                        passed: review.selectedInputsMatchDecodedPSKB
                    ),
                    ProtectedVaultSecurityCheck(
                        title: "Vault destination and amount match",
                        passed: review.vaultDepositMatches
                    ),
                    ProtectedVaultSecurityCheck(
                        title: "All change outputs belong to this wallet",
                        passed: review.changeOutputsMatchWallet
                    ),
                    ProtectedVaultSecurityCheck(
                        title: "Fee matches decoded input and output totals",
                        passed: review.feeMatchesInputOutputTotals
                    )
                ])
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }

            Section {
                VStack(spacing: 12) {
                    if !usesLocalCovenantSigning {
                        Button("Sign Transaction") { showingM5Signing = true }
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 12)
                    }
                    if usesLocalCovenantSigning {
                        Button {
                            Task { await authorizeAndContinueFunding() }
                        } label: {
                            BroadcastTransactionLabel(isBusy: isBroadcastingTestnet || isAuthorizingFunding)
                                .padding(.vertical, 12)
                        }
                    }
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: true))
                .disabled(isBroadcastingTestnet || isAuthorizingFunding || testnetTransactionID != nil)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            }
            if let fundingError {
                Section { Text(fundingError).foregroundStyle(.red).font(.footnote) }
            }
        }
        .listSectionSpacing(12)
        .navigationTitle("Review Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showingM5Signing) {
            VerifiedSigningPreparationView(
                review: signingReview, protectedVaultMode: true,
                onVaultBroadcast: { signed in
                    isBroadcastingTestnet = true
                    defer { isBroadcastingTestnet = false }
                    return try await broadcastSignedFunding(signed)
                },
                onVaultReviewChecks: { signed in try await verifySignedFundingReview(signed) },
                onBroadcastComplete: { transactionID in onBroadcast(transactionID, broadcastWarning) },
                onComplete: { showingM5Signing = false }
            )
        }
    }

    private var signingReview: VerifiedTransactionReview {
        VerifiedTransactionReview(
            profileID: review.profileID,
            destination: review.vaultAddress,
            amountSompi: review.depositSompi,
            feeSompi: review.feeSompi,
            changeSompi: review.changeSompi,
            selectedInputCount: review.inputCount,
            selectedOutpoints: review.selectedOutpoints,
            unsignedPSKB: review.unsignedPSKB,
            verifiedDigest: review.digest,
            selectedInputsVerified: review.selectedInputsMatchDecodedPSKB,
            destinationVerified: review.vaultDepositMatches,
            changeVerified: review.changeOutputsMatchWallet,
            feeVerified: review.feeMatchesInputOutputTotals,
            changeOutputs: review.changeOutputs
        )
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    @MainActor
    private func verifySignedFundingReview(_ signed: String) async throws -> [ProtectedVaultSecurityCheck] {
        guard let context = review.context,
              let profile = walletStore.profiles.first(where: { $0.id == review.profileID && $0.network == preferences.network.rawValue }),
              let vault = protectedVaultStore.vaults.first(where: { $0.id == review.vaultID }),
              let ownerIndex = vault.ownerDerivationIndex, let recovery = vault.recoveryAddress,
              let recoveryPath = vault.recoveryPath,
              vault.approvedAddresses == review.approvedAddresses,
              vault.recoveryAddress == review.recoveryAddress else { throw VaultFundingBuildError.walletStateChanged }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
        let digest = SHA256.hash(data: Data(review.unsignedPSKB.utf8)).map { String(format: "%02x", $0) }.joined()
        guard digest == review.digest else { throw KasSignerEngine.EngineError.javascript("The funding transaction changed. Prepare it again.") }
        let unsigned = try await engine.summarizePSKB(review.unsignedPSKB, network: preferences.network)
        let summary = try await engine.summarizePSKB(signed, network: preferences.network)
        try SignedProtectedVaultFundingVerifier.verify(unsigned: unsigned, signed: summary)
        let derived = try await engine.deriveProtectedVault(profile: profile, receiveIndex: ownerIndex,
            approvedAddresses: vault.approvedAddresses, recoveryAddress: recovery,
            emergencyAnytime: recoveryPath == .emergencyAnytime,
            delayDAA: try engine.protectedVaultDelayDAA(vault), scriptVersion: vault.effectiveScriptVersion)
        guard derived.redeemScriptHex.caseInsensitiveCompare(vault.redeemScriptHex ?? "") == .orderedSame,
              derived.vaultAddress.caseInsensitiveCompare(review.vaultAddress) == .orderedSame else {
            throw KasSignerEngine.EngineError.javascript("The saved vault rules changed. Prepare funding again.")
        }
        let plan = try ProtectedVaultFundingPlan(inputs: review.selectedInputs, depositSompi: review.depositSompi, feeSompi: review.feeSompi)
        for change in review.changeOutputs {
            guard profile.changeAddresses.indices.contains(change.addressIndex),
                  profile.changeAddresses[change.addressIndex].caseInsensitiveCompare(change.address) == .orderedSame else {
                throw VaultFundingBuildError.walletStateChanged
            }
        }
        _ = try ProtectedVaultFundingVerifier.verify(summary: summary, plan: plan,
            vaultAddress: derived.vaultAddress, expectedChangeAddress: review.changeOutputs.first?.address,
            requiresExactFee: true)
        try await engine.verifyStandardPSKBSignatures(signed)
        _ = try await engine.finalizeSignedPSKB(signed)
        await syncService.refresh(.init(reason: .transactionValidation, work: [.wallet]),
            profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
        guard syncService.state == .connected, let current = syncService.snapshot?.utxos,
              !review.selectedInputs.isEmpty,
              review.selectedInputs.allSatisfy({ selected in current.contains { VaultLiveOutputVerifier.unchanged($0, reviewed: selected) } }) else {
            throw KasSignerEngine.EngineError.javascript("The selected funding inputs changed. Prepare funding again.")
        }
        try Task.checkCancellation()
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
        return [
            .init(title: "Selected funding inputs are verified and unspent", passed: true),
            .init(title: "Vault destination and deposit match", passed: true),
            .init(title: "Wallet change verified", passed: true),
            .init(title: "Fee matches signed input and output totals", passed: true),
            .init(title: "Funding signatures verified", passed: true),
            .init(title: "Covenant matches saved vault rules", passed: true)
        ]
    }

    @MainActor
    private func broadcastSignedFunding(_ signed: String) async throws -> String {
        guard testnetTransactionID == nil else { throw VaultFundingBuildError.walletStateChanged }
        guard protectedVaultStore.storageError == nil || protectedVaultStore.retryStorage() else {
            throw KasSignerEngine.EngineError.javascript(protectedVaultStore.storageError ?? "Vault storage is unavailable.")
        }
        if protectedVaultStore.fundingAttempt(id: review.vaultID, type: .protected) == nil {
            _ = try await verifySignedFundingReview(signed)
        }
        _ = try await protectedVaultStore.stageFundingBroadcast(id: review.vaultID, type: .protected, signed: signed,
            network: preferences.network, amount: review.depositSompi, fee: review.feeSompi, engine: engine)
        guard let context = review.context else { throw VaultFundingBuildError.walletStateChanged }
        try CovenantNetworkPolicy.requireCurrentReview(context,
            current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
            accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
        guard let profile = walletStore.profiles.first(where: { $0.id == review.profileID }) else { throw VaultFundingBuildError.walletStateChanged }
        let txid = try await protectedVaultStore.submitFundingBroadcast(id: review.vaultID, type: .protected,
            profile: profile, network: preferences.network, engine: engine, node: preferences.nodeConfiguration,
            verifyContext: {
                try CovenantNetworkPolicy.requireCurrentReview(context,
                    current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                    accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
            })
        testnetTransactionID = txid
        let vaultRecorded = protectedVaultStore.storageError == nil
        let walletRecorded = walletStore.recordBroadcastedTransaction(profileID: review.profileID,
            transactionID: txid, destination: review.vaultAddress, amountSompi: review.depositSompi,
            feeSompi: review.feeSompi, committedChangeIndices: review.changeOutputs.map(\.addressIndex))
        broadcastWarning = (!vaultRecorded || !walletRecorded)
            ? "The transaction was broadcast, but its local record could not be saved. Keep transaction ID \(txid) and refresh before sending again."
            : nil
        return txid
    }

    private var usesLocalCovenantSigning: Bool {
        preferences.network == .testnet10
            && walletStore.profiles.first(where: { $0.id == review.profileID })?.isLocalTestnetWallet == true
    }

    @MainActor
    private func signAndBroadcastVerifiedFunding() async {
        guard !isBroadcastingTestnet, usesLocalCovenantSigning else { return }
        isBroadcastingTestnet = true
        fundingError = nil
        defer { isBroadcastingTestnet = false }
        do {
            let mnemonic = try TestnetSeedStore.load(for: review.profileID)
            let signed = try await engine.signTestnet10FundingPSKB(review.unsignedPSKB, mnemonic: mnemonic)
            let txid = try await broadcastSignedFunding(signed)
            onBroadcast(txid, broadcastWarning)
        } catch { fundingError = error.localizedDescription }
    }

    @MainActor
    private func authorizeAndContinueFunding() async {
        guard !isAuthorizingFunding, !isBroadcastingTestnet,
              testnetTransactionID == nil else { return }
        isAuthorizingFunding = true
        fundingError = nil
        let authorized = await appLockService.authorizeProtectedVaultFunding()
        isAuthorizingFunding = false

        guard authorized else {
            if let authenticationError = appLockService.authenticationError {
                fundingError = "Authentication failed: \(authenticationError)"
            }
            return
        }

        if usesLocalCovenantSigning {
            await signAndBroadcastVerifiedFunding()
        } else {
            showingM5Signing = true
        }
    }
}

private enum VaultFundingBuildError: LocalizedError {
    case walletStateChanged
    case invalidPlan
    case feeEstimateUnavailable

    var errorDescription: String? {
        switch self {
        case .walletStateChanged:
            return "The wallet address state changed. Return to the wallet and try again."
        case .invalidPlan:
            return "The funding inputs cannot cover the vault deposit and selected fee, or the vault address is unavailable."
        case .feeEstimateUnavailable:
            return "A fresh network fee estimate could not be loaded. Refresh the estimate and try again."
        }
    }
}

private func protectedVaultNormalFeeEstimate(
    estimate: FeeEstimate,
    inputCount: Int
) -> UInt64? {
    let normalRate = estimate.normalSompiPerGram
    guard normalRate.isFinite, normalRate > 0 else { return nil }

    let baselineMass = ceil(Double(estimate.suggestedFee) / normalRate)
    let extraInputMass = Double(max(0, inputCount - 1)) * 1_115
    let fee = max(Double(estimate.suggestedFee), ceil((baselineMass + extraInputMass) * normalRate))
    guard fee.isFinite, fee > 0, fee <= Double(UInt64.max) else { return nil }
    return UInt64(fee)
}

private enum VaultFundingFeeChoice: String, CaseIterable, Identifiable {
    case low, normal, priority, custom

    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

struct SendTransactionTypeSelectionView: View {
    let profile: WalletProfile
    @Binding var showingSendFlow: Bool
    var onTestnetBroadcast: ((String) -> Void)? = nil

    @State private var selectedType: SendTransactionType = .standard
    @State private var showingUTXOSelection = false

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    transactionTypeCard(
                        .standard,
                        title: "Standard",
                        subtitle: "1–4 recipients • 0–1 change outputs",
                        detail: "The simplest option with the lowest transaction fee.",
                        systemImage: "arrow.up.right"
                    )

                    transactionTypeCard(
                        .privacyFocused,
                        title: "Privacy",
                        subtitle: "1–4 recipients • 2–4 change outputs",
                        detail: "Splits change across fresh wallet addresses for added ambiguity.",
                        systemImage: "shield.lefthalf.filled"
                    )

                    transactionTypeCard(
                        .decoy,
                        title: "Decoy",
                        subtitle: "1 recipient • 4 change outputs",
                        detail: "Creates a matching decoy amount and additional change outputs.",
                        systemImage: "theatermasks"
                    )
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .background(Color(.systemGroupedBackground))

            Button {
                showingUTXOSelection = true
            } label: {
                Text("Continue")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentColor)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
        .navigationTitle("Transaction Type")
        .navigationBarTitleDisplayMode(.inline)
        .background(Color(.systemGroupedBackground))
        .navigationDestination(isPresented: $showingUTXOSelection) {
            SendUTXOSelectionView(
                profile: profile,
                transactionType: selectedType,
                clearSelectionOnAppear: true,
                showingSendFlow: $showingSendFlow,
                onTestnetBroadcast: onTestnetBroadcast
            )
        }
    }

    private func transactionTypeCard(
        _ type: SendTransactionType,
        title: String,
        subtitle: String,
        detail: String,
        systemImage: String
    ) -> some View {
        Button {
            selectedType = type
        } label: {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 5) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)

                    Text(subtitle)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(accentColor)

                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: selectedType == type ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selectedType == type ? accentColor : Color.secondary)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                selectedType == type
                    ? accentColor.opacity(0.12)
                    : Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        selectedType == type ? accentColor : Color.clear,
                        lineWidth: 1.5
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(SubtlePressButtonStyle())
        .accessibilityLabel("\(title). \(subtitle). \(detail)")
        .accessibilityAddTraits(selectedType == type ? .isSelected : [])
    }
}

struct UTXOOutputTypeCaption: View {
    let utxos: [WalletUTXO]

    var body: some View {
        if let type = WalletUTXO.outputTypeSummary(for: utxos) {
            Text(type)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// Read-only rendering of the saved UTXO status, shared by the UTXO tab and
/// every selection list. Status editing remains in the UTXO tab's Menu.
struct UTXOKYCStatusBadge: View {
    let status: UTXOKYCStatus?

    private var tint: Color {
        switch status {
        case .kyc: .red
        case .nonKYC: .green
        case nil: .secondary
        }
    }

    private var symbol: String {
        switch status {
        case .kyc: "exclamationmark.shield.fill"
        case .nonKYC: "checkmark.shield.fill"
        case nil: "shield.lefthalf.filled"
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
            Text(status?.title ?? "Set status")
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.bold))
        }
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.14), in: Capsule())
        .foregroundStyle(tint)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.map { "KYC status: \($0.title)" } ?? "Set KYC status")
    }
}

struct SendUTXOSelectionView: View {
    let profile: WalletProfile
    let transactionType: SendTransactionType
    let clearSelectionOnAppear: Bool
    @Binding var showingSendFlow: Bool
    var onTestnetBroadcast: ((String) -> Void)? = nil
    var protectedVaultSelection: (([WalletUTXO]) -> Void)? = nil
    var initialProtectedVaultUTXOs: [WalletUTXO] = []
    var selectionButtonTitle: String? = nil

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var priceService: PriceService
    @State private var showingUTXOSelectionLimit = false
    @State private var showingSessionError = false
    @State private var showingDestination = false
    @State private var activeSessionID: UUID?
    @State private var activeSession: SendSession?

    private var destinationSession: SendSession? {
        guard let id = activeSessionID else { return nil }
        if let live = walletStore.sendSession(id: id, profileID: profile.id) { return live }
        // A successful broadcast clears the live send session. Retain the matching
        // Tangem view snapshot until the receipt dismisses the whole send flow.
        guard profile.isTangemWallet, let saved = activeSession,
              saved.id == id, saved.profileID == profile.id else { return nil }
        return saved
    }

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        Group {
            if utxos.isEmpty {
                ContentUnavailableView(
                    "No Spendable UTXOs",
                    systemImage: "square.stack.3d.up.slash",
                    description: Text("Refresh the wallet before creating a transaction.")
                )
            } else {
                VStack(spacing: 0) {
                    selectionHeader
                        .padding(.horizontal, 14)
                        .padding(.top, 8)
                        .padding(.bottom, 10)
                        .background(Color(.systemGroupedBackground))

                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(utxos) { utxo in
                                sendUTXOCard(utxo)
                            }
                        }
                        .padding(.top, 2)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 20)
                    }
                    .background(Color(.systemGroupedBackground))

                    Button {
                        if let protectedVaultSelection {
                            protectedVaultSelection(selectedUTXOs)
                            dismiss()
                            return
                        }
                        startSendSession()
                    } label: {
                        Text(selectionButtonTitle ?? (selectedUTXOs.count == 1 ? "Spend UTXO" : "Spend UTXOs"))
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: protectedVaultSelection != nil))
                    .disabled(
                        selectedUTXOs.isEmpty
                            || (protectedVaultSelection != nil && selectedTotalSompi == nil)
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background {
                        if protectedVaultSelection == nil {
                            Rectangle().fill(.ultraThinMaterial)
                        }
                    }
                }
            }
        }
        .navigationTitle("Select UTXOs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !utxos.isEmpty {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Select UTXOs")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        UTXOOutputTypeCaption(utxos: utxos)
                    }
                }
            }
        }
        .background(Color(.systemGroupedBackground))
        .navigationDestination(isPresented: $showingDestination) {
            if let activeSessionID,
               let session = destinationSession {
                SendDestinationView(
                    profile: profile,
                    selectedUTXOs: session.selectedUTXOs,
                    transactionType: session.transactionType,
                    sessionID: activeSessionID,
                    showingSendFlow: $showingSendFlow,
                    onTestnetBroadcast: onTestnetBroadcast
                )
            }
        }
        .onAppear {
            coinControlStore.activate(profile: profile)
            if protectedVaultSelection != nil {
                coinControlStore.clearSelection()
                let selectedIDs = Set(initialProtectedVaultUTXOs.map(\.id))
                for utxo in utxos where selectedIDs.contains(utxo.id) {
                    _ = coinControlStore.toggle(utxo)
                }
            } else if clearSelectionOnAppear {
                coinControlStore.clearSelection()
            }
        }
        .alert("Eight-UTXO limit", isPresented: $showingUTXOSelectionLimit) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("KasSigner-iOS supports at most 8 selected UTXOs in one transaction. Additional UTXOs were not selected.")
        }
        .alert("Send could not begin", isPresented: $showingSessionError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(sendSessionErrorMessage)
        }
    }

    private var sendSessionErrorMessage: String {
        switch transactionType {
        case .standard:
            "No fresh change address is available. Refresh the wallet and try again."
        case .privacyFocused:
            "Privacy-Focused Send requires at least two available change addresses. Refresh the wallet and try again."
        case .decoy:
            "Decoy Transaction requires at least four available change addresses. Refresh the wallet and try again."
        }
    }

    private func startSendSession() {
        guard let session = walletStore.beginSendSession(
            profileID: profile.id,
            selectedUTXOs: selectedUTXOs,
            transactionType: transactionType
        ) else {
            showingSessionError = true
            return
        }
        activeSessionID = session.id
        activeSession = session
        showingDestination = true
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

    private var selectedUTXOs: [WalletUTXO] {
        coinControlStore.selectedUTXOs(from: utxos)
    }

    private var maximumSelectableCount: Int {
        min(utxos.count, UTXOCoinControlStore.maximumSelectedUTXOs)
    }

    private var selectedTotalSompi: UInt64? {
        selectedUTXOs.reduce(into: UInt64?.some(0)) { total, utxo in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(utxo.amount)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private var selectionHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(selectedUTXOs.count) of \(maximumSelectableCount) selected")
                    .font(.headline)
                Text(
                    selectedTotalSompi.map {
                        "\(formatKas(sompi: $0)) total"
                    } ?? "Invalid total"
                )
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if selectedUTXOs.isEmpty {
                Button("Select All") {
                    if coinControlStore.selectAll(utxos) > 0 {
                        showingUTXOSelectionLimit = true
                    }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
            } else if !selectedUTXOs.isEmpty {
                Button("Clear All") {
                    coinControlStore.clearSelection()
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 11)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func sendUTXOCard(_ utxo: WalletUTXO) -> some View {
        let selected = coinControlStore.isSelected(utxo)
        let label = coinControlStore.label(for: utxo)

        return Button {
            if !coinControlStore.toggle(utxo) {
                showingUTXOSelectionLimit = true
            }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(formatKas(sompi: utxo.amount))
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
                        UTXOKYCStatusBadge(status: coinControlStore.kycStatus(for: utxo))

                        Text(utxoTypeLabel(for: utxo))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 5) {
                    Text("Transaction ID")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Text(utxo.txID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Label")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 46, alignment: .leading)

                    if !label.isEmpty {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
                        selected ? accentColor.opacity(0.78) : Color.primary.opacity(0.05),
                        lineWidth: selected ? 2 : 1
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(SubtlePressButtonStyle())
    }

    private func formatKas(sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (profile.network == KaspaNetwork.testnet10.rawValue ? "TKAS" : "KAS")
    }

    private func utxoTypeLabel(for utxo: WalletUTXO) -> String {
        switch utxo.derivationChain?.lowercased() {
        case "receive": "Receive"
        case "change": "Change"
        default: "Unknown"
        }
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
}
