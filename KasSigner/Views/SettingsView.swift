import SwiftUI
import UIKit
import LocalAuthentication
import UniformTypeIdentifiers

struct SettingsView: View {
    let onWalletSelected: ((WalletProfile) -> Void)?

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var appLockService: AppLockService
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var liveRPCService: KaspaLiveRPCService
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @State private var isDeriving = false
    @State private var derivationError: String?
    @State private var profileBeingRenamed: WalletProfile?
    @State private var renameDraft = ""
    @State private var profilePendingDeletion: WalletProfile?
    @State private var showingAccountReorder = false
    @State private var recoveryWordsRequestID = UUID()
    @State private var revealedTestnetWords: String?
    @State private var seedRevealError: String?
    @State private var vaultRecoveryDocument: ProtectedVaultRecoveryDocument?
    @State private var vaultRecoveryProfile: WalletProfile?
    @State private var vaultRecoveryExportFilename = "Vault-Recovery-Account"
    @State private var showingVaultExport = false
    @State private var showingVaultImport = false
    @State private var vaultRecoveryMessage: String?

    init(onWalletSelected: ((WalletProfile) -> Void)? = nil) {
        self.onWalletSelected = onWalletSelected
    }

    var body: some View {
        NavigationStack {
            settingsList
        }
    }

    private var settingsList: some View {
        List {
                if let recoveryMessage = walletStore.accountDeletionRecoveryMessage {
                    Section("Account cleanup") {
                        Label(recoveryMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }

                if !walletStore.activeProfiles.isEmpty {
                    Section("Accounts") {
                        ForEach(walletStore.activeProfiles) { profile in
                            Button {
                                if let onWalletSelected {
                                    onWalletSelected(profile)
                                } else {
                                    walletStore.selectedProfileID = profile.id
                                    syncService.preload(profile: profile)
                                }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(profile.name)
                                        Text(profile.isLocalTestnetWallet ? "Testnet 10 account" : "Watch-only account")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if profile.id == walletStore.selectedProfile?.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(.tint)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SubtlePressButtonStyle())
                            .contextMenu {
                                Button {
                                    beginRenaming(profile)
                                } label: {
                                    Label {
                                        Text("Rename")
                                    } icon: {
                                        Image(uiImage: primaryMenuIcon("pencil"))
                                    }
                                }

                                Button {
                                    copyKpub(profile)
                                } label: {
                                    Label {
                                        Text("Copy kpub")
                                    } icon: {
                                        Image(uiImage: primaryMenuIcon("doc.on.doc"))
                                    }
                                }

                                if KaspaNetwork(rawValue: profile.network) != nil {
                                    Button("Export Vault Recovery File") {
                                        exportVaultRecoveryFile(for: profile)
                                    }
                                    Button("Import Vault Recovery File") {
                                        vaultRecoveryProfile = profile
                                        showingVaultImport = true
                                    }
                                }

                                Divider()

                                Button(role: .destructive) {
                                    profilePendingDeletion = profile
                                } label: {
                                    Label {
                                        Text("Delete")
                                    } icon: {
                                        Image(uiImage: destructiveMenuIcon("trash"))
                                    }
                                }
                            }
                        }
                    }
                }

                Section {
                    NavigationLink {
                        SecuritySettingsView()
                    } label: {
                        Text("Security")
                    }
                }

                Section {
                    Picker("Theme", selection: $preferences.appearanceTheme) {
                        ForEach(AppearanceTheme.allCases) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }

                    Picker("Decimals", selection: $preferences.kasBalanceDecimalPlaces) {
                        ForEach(KasBalanceDecimalPlaces.allCases) { decimalPlaces in
                            Text(decimalPlaces.title).tag(decimalPlaces)
                        }
                    }

                    NavigationLink {
                        OtherSettingsView()
                    } label: {
                        Text("Currency")
                    }

                    NavigationLink {
                        TabsSettingsView()
                    } label: {
                        Text("Tabs")
                    }

                    NavigationLink {
                        NotificationsSettingsView()
                    } label: {
                        Text("Notifications")
                    }

                    Picker("Explorer", selection: $preferences.explorer) {
                        ForEach(ExplorerChoice.allCases) { explorer in
                            Text(explorer.title).tag(explorer)
                        }
                    }

                    Toggle("Graph Colors", isOn: $preferences.showsGraphColors)

                    Picker("UTXO Card Default", selection: $preferences.utxoCardDefault) {
                        ForEach(UTXOCardDefault.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }

                    Picker("Address Status", selection: $preferences.addressStatusDisplayMode) {
                        ForEach(AddressStatusDisplayMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }

                    Toggle("Open to Fresh Address", isOn: $preferences.openToFreshAddress)
                } header: {
                    Text("Preferences")
                }
                .disabled(walletStore.selectedProfile == nil)

                Section {
                    Picker("Kaspa Network", selection: $preferences.network) {
                        ForEach(KaspaNetwork.allCases) { network in
                            Text(network.title).tag(network)
                        }
                    }

                    if preferences.network == .mainnet {
                        Menu {
                            ForEach(NodeConnectionMode.allCases) { mode in
                                Button {
                                    preferences.nodeMode = mode
                                } label: {
                                    if preferences.nodeMode == mode {
                                        Label(mode.title, systemImage: "checkmark")
                                    } else {
                                        Text(mode.title)
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                Text(preferences.nodeMode.title)
                                    .foregroundStyle(.tint)
                                Spacer()
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                            .contentShape(Rectangle())
                        }
                    } else {
                        LabeledContent("Node", value: "Automatic")
                    }

                    if preferences.activeNodeMode == .custom {
                        TextField("wss://your-node.example", text: $preferences.customNodeURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                    }

                    statusRow
                } header: {
                    Text("Network")
                } footer: {
                    if preferences.activeNodeMode == .automatic {
                    } else {
                        Text("Connect directly to your own Kaspa node. Wallet access requires a public ws:// or wss:// wRPC endpoint with UTXO indexing enabled.")
                    }
                }

                if preferences.network == .testnet10,
                   let profile = walletStore.selectedProfile, profile.isLocalTestnetWallet {
                    Section {
                        Button("Show Recovery Words") {
                            Task { await revealTestnetWords(for: profile) }
                        }
                    }
                }

                if let profile = walletStore.selectedProfile {
                    Section {
                        LabeledContent("Receive addresses", value: "\(profile.receiveAddresses.count)")
                        LabeledContent("Change addresses", value: "\(profile.changeAddresses.count)")
                        Button {
                            Task { await deriveMoreAddresses(profile) }
                        } label: {
                            if isDeriving {
                                ProgressView()
                            } else {
                                Text("Derive 20 More")
                            }
                        }
                        .disabled(isDeriving || syncService.isCheckingHistoricalAddresses)
                        Button {
                            Task {
                                await syncService.refresh(
                                    .init(reason: .manual, work: [.historicalAddresses]),
                                    profile: profile, walletStore: walletStore,
                                    engine: engine, preferences: preferences
                                )
                            }
                        } label: {
                            HStack {
                                Text("Check Address Coverage")
                                Spacer()
                                if syncService.isCheckingHistoricalAddresses {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isDeriving || syncService.isCheckingHistoricalAddresses
                                  || profile.requiresInitialDiscovery || profile.requiresInitialHistorySync)
                        if let checked = profile.lastHistoricalDiscoveryAt {
                            LabeledContent("Last checked", value: checked.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary)
                        }
                        if let error = syncService.historicalDiscoveryError {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                    } header: {
                        Text("Address Derivation")
                    }
                }

                Section("About") {
                    LabeledContent("App", value: "KasSigner-iOS")
                    LabeledContent(
                        "Version",
                        value: Bundle.main.object(
                            forInfoDictionaryKey: "CFBundleShortVersionString"
                        ) as? String ?? "—"
                    )

                    Link(destination: URL(string: "https://github.com/kas-builder/KasSigner-iOS")!) {
                        HStack {
                            Text("GitHub")
                            Spacer()
                            Image("GitHubMark")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 20, height: 20)
                        }
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { clearRevealedWords() }
            }
            .onDisappear { clearRevealedWords() }
            .sheet(isPresented: Binding(
                get: { revealedTestnetWords != nil },
                set: { if !$0 { revealedTestnetWords = nil } }
            )) {
                TestnetRecoveryWordsView(words: revealedTestnetWords ?? "") {
                    revealedTestnetWords = nil
                }
            }
            .alert("Account Status", isPresented: Binding(
                get: { seedRevealError != nil },
                set: { if !$0 { seedRevealError = nil } }
            )) {
                Button("OK", role: .cancel) { seedRevealError = nil }
            } message: {
                Text(seedRevealError ?? "")
            }
            .alert("Rename Account", isPresented: renameAlertIsPresented) {
                TextField("Account name", text: $renameDraft)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()

                Button("Cancel", role: .cancel) {
                    clearRenameState()
                }

                Button("Save") {
                    saveRenamedProfile()
                }
                .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("Enter a new name for this watch-only account.")
            }
            .navigationTitle("Settings")
            .toolbar {
                if walletStore.activeProfiles.count > 1 {
                    Button("Edit") {
                        showingAccountReorder = true
                    }
                }
            }
            .sheet(isPresented: $showingAccountReorder) {
                AccountReorderView()
                    .environmentObject(walletStore)
            }
            .confirmationDialog(
                "Delete Account?",
                isPresented: deleteConfirmationIsPresented,
                titleVisibility: .visible,
                presenting: profilePendingDeletion
            ) { profile in
                Button("Delete Account", role: .destructive) {
                    deleteProfile(profile)
                }

                Button("Cancel", role: .cancel) {
                    profilePendingDeletion = nil
                }
            } message: { profile in
                Text(
                    "This removes “\(profile.name)” from this iPhone. "
                        + "It does not affect funds or the KasSigner device. "
                        + "Wallet preferences, transaction labels, UTXO labels, and KYC badges are kept for future imports. "
                        + (protectedVaultStore.vaults(for: profile.id).isEmpty
                           ? ""
                           : "This account has saved vaults. Keep your recovery words and export their vault records before deleting it.")
                )
            }
            .alert("Address Derivation Failed", isPresented: Binding(
                get: { derivationError != nil },
                set: { if !$0 { derivationError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(derivationError ?? "Unknown error")
            }
            .fileExporter(isPresented: $showingVaultExport,
                          document: vaultRecoveryDocument,
                          contentType: .json,
                          defaultFilename: vaultRecoveryExportFilename) { result in
                if case .failure(let error) = result {
                    vaultRecoveryMessage = "Could not export the vault recovery file: \(error.localizedDescription)"
                }
                vaultRecoveryDocument = nil
            }
            .fileImporter(isPresented: $showingVaultImport,
                          allowedContentTypes: [.json]) { result in
                Task { await importVaultRecoveryFile(result) }
            }
            .alert("Vault Recovery", isPresented: Binding(
                get: { vaultRecoveryMessage != nil },
                set: { if !$0 { vaultRecoveryMessage = nil } }
            )) {
                Button("OK", role: .cancel) { vaultRecoveryMessage = nil }
            } message: {
                Text(vaultRecoveryMessage ?? "")
            }
    }

    private var renameAlertIsPresented: Binding<Bool> {
        Binding(
            get: { profileBeingRenamed != nil },
            set: { isPresented in
                if !isPresented {
                    clearRenameState()
                }
            }
        )
    }

    private var deleteConfirmationIsPresented: Binding<Bool> {
        Binding(
            get: { profilePendingDeletion != nil },
            set: { isPresented in
                if !isPresented {
                    profilePendingDeletion = nil
                }
            }
        )
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack {
            Text("Node Status")
            Spacer()
            switch liveRPCService.state {
            case .failed:
                Text("No connection")
                    .foregroundStyle(.red)
            case .connecting:
                Text("Connecting...")
                    .foregroundStyle(.yellow)
            case .reconnecting:
                Text("Reconnecting...")
                    .foregroundStyle(.yellow)
            case .connected:
                Text("Connected")
                    .foregroundStyle(.green)
            case .idle:
                Text(syncService.isNetworkAvailable ? "Ready" : "No connection")
                    .foregroundStyle(
                        syncService.isNetworkAvailable ? Color.secondary : Color.red
                    )
            }
        }
    }

    private func refreshSelectedAccount() async {
        guard let profile = walletStore.selectedProfile else { return }
        await syncService.refresh(
            .init(reason: .nodeSettingsChanged),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
    }

    private func primaryMenuIcon(_ systemName: String) -> UIImage {
        UIImage(systemName: systemName)?
            .withTintColor(.label, renderingMode: .alwaysOriginal)
            ?? UIImage()
    }

    private func destructiveMenuIcon(_ systemName: String) -> UIImage {
        UIImage(systemName: systemName)?
            .withTintColor(.systemRed, renderingMode: .alwaysOriginal)
            ?? UIImage()
    }

    private func beginRenaming(_ profile: WalletProfile) {
        profileBeingRenamed = profile
        renameDraft = profile.name
    }

    private func clearRenameState() {
        profileBeingRenamed = nil
        renameDraft = ""
    }

    private func saveRenamedProfile() {
        let cleanedName = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var profile = profileBeingRenamed, !cleanedName.isEmpty else { return }
        profile.name = cleanedName
        walletStore.update(profile)
        clearRenameState()
    }

    private func copyKpub(_ profile: WalletProfile) {
        PrivatePasteboard.copy(profile.kpub)
        copyFeedbackCenter.showCopied(profile.kpub, label: "kpub")
    }

    private func exportVaultRecoveryFile(for profile: WalletProfile) {
        do {
            vaultRecoveryDocument = try protectedVaultStore.recoveryDocument(for: profile)
            let allowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_()"))
            let safeAccountName = String(profile.name.unicodeScalars.filter(allowedCharacters.contains))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            vaultRecoveryExportFilename = "Vault-Recovery-\(safeAccountName.isEmpty ? "Account" : safeAccountName)"
            showingVaultExport = true
        } catch {
            vaultRecoveryMessage = "Could not prepare the vault recovery file: \(error.localizedDescription)"
        }
    }

    @MainActor
    private func importVaultRecoveryFile(_ result: Result<URL, Error>) async {
        guard let profile = vaultRecoveryProfile else { return }
        defer { vaultRecoveryProfile = nil }
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let document = ProtectedVaultRecoveryDocument(data: try Data(contentsOf: url))
            let imported = try await protectedVaultStore.restoreRecoveryDocument(
                document, for: profile, engine: engine
            )
            if imported.totalImported == 0 && imported.updatedRecords > 0 {
                vaultRecoveryMessage = "Updated records: \(imported.updatedRecords)\n\nRefresh the wallet to verify current on-chain status."
            } else if imported.totalImported == 0 {
                vaultRecoveryMessage = imported.recordsInFile == 0
                    ? "This file contains no vault records or setup drafts for “\(profile.name)”."
                    : "No new records were imported to “\(profile.name)”. All records from this file are already present."
            } else {
                vaultRecoveryMessage = "Imported to “\(profile.name)”:\n"
                    + "Protected Vaults: \(imported.protectedVaults)\n"
                    + "Time-Locked Vaults: \(imported.timeLockedVaults)\n"
                    + "Protected setup drafts: \(imported.protectedSetupDrafts)\n"
                    + "Time-Locked setup drafts: \(imported.timeLockedSetupDrafts)\n"
                    + (imported.updatedRecords > 0 ? "Updated records: \(imported.updatedRecords)\n\n" : "\n")
                    + "Refresh the wallet to verify current on-chain status."
            }
        } catch {
            vaultRecoveryMessage = "Vault recovery failed: \(error.localizedDescription)"
        }
    }

    private func deleteProfile(_ profile: WalletProfile) {
        guard walletStore.profiles.contains(where: { $0.id == profile.id }) else {
            return
        }

        guard coinControlStore.prepareForRemoval(profile) else {
            profilePendingDeletion = nil
            return
        }

        guard protectedVaultStore.registerWallet(profile) else {
            seedRevealError = "Vault records could not be saved. Account deletion was canceled."
            profilePendingDeletion = nil
            return
        }

        let wasSelected = walletStore.selectedProfile?.id == profile.id
        let result = walletStore.deleteAccount(profileID: profile.id) { removedProfileID in
            WalletSnapshotCache.shared.remove(profileID: removedProfileID)
            coinControlStore.removeProfileSession(profileID: removedProfileID)
        }

        if wasSelected && !walletStore.profiles.contains(where: { $0.id == profile.id }) {
            syncService.reset()
        }

        switch result {
        case .deleted:
            break
        case .profilePersistenceFailed:
            seedRevealError = profile.network == KaspaNetwork.testnet10.rawValue
                ? "The Testnet recovery words were removed, but the account profile could not yet be saved as deleted. The account is hidden from active wallets while deletion retries."
                : "The account could not yet be saved as deleted. It is hidden from active wallets while deletion retries."
        case .seedCleanupPending:
            seedRevealError = "The account is hidden from active wallets because its Testnet recovery words could not yet be removed from Keychain. Deletion will retry when the app is reopened."
        case .journalPersistenceFailed:
            seedRevealError = walletStore.accountDeletionRecoveryMessage
                ?? "Account deletion could not be fully verified. Check the account list before trying again."
        }

        profilePendingDeletion = nil
    }

    private func deriveMoreAddresses(_ profile: WalletProfile) async {
        isDeriving = true
        defer { isDeriving = false }

        do {
            let result = try await engine.extendAddresses(for: profile)
            var updated = profile
            updated.receiveAddresses = result.receiveAddresses
            updated.changeAddresses = result.changeAddresses
            walletStore.update(updated)
            await refreshSelectedAccount()
        } catch {
            derivationError = error.localizedDescription
        }
    }

    @MainActor
    private func clearRevealedWords() {
        recoveryWordsRequestID = UUID()
        revealedTestnetWords = nil
    }

    @MainActor
    private func revealTestnetWords(for profile: WalletProfile) async {
        let requestID = UUID()
        recoveryWordsRequestID = requestID
        guard profile.isLocalTestnetWallet else { return }
        let context = LAContext()
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            seedRevealError = policyError?.localizedDescription ?? "Face ID or device passcode is unavailable."
            return
        }
        do {
            let authorized = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "Show Testnet 10 recovery words"
            )
            guard authorized, scenePhase != .background, recoveryWordsRequestID == requestID,
                  walletStore.selectedProfileID == profile.id,
                  !appLockService.requiresForegroundAuthentication else { return }
            revealedTestnetWords = try TestnetSeedStore.load(for: profile.id)
        } catch {
            seedRevealError = error.localizedDescription
        }
    }
}

private struct TestnetRecoveryWordsView: View {
    let words: String
    let onDismiss: () -> Void
    @State private var didCopy = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Testnet 10 recovery words")
                        .font(.title2.bold())
                    Text(words)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    Button {
                        PrivatePasteboard.copy(words)
                        didCopy = true
                    } label: {
                        Label(didCopy ? "Copied to clipboard" : "Copy all 12 words", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .padding()
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                    .sensoryFeedback(.success, trigger: didCopy)
                }
                .padding()
            }
            .navigationTitle("Recovery Words")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onDismiss)
                }
            }
        }
    }
}

private struct AccountReorderView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.dismiss) private var dismiss
    @State private var saveError: String?

    var body: some View {
        let network = walletStore.activeNetwork
        NavigationStack {
            List {
                Section("Accounts") {
                    ForEach(walletStore.activeProfiles) { profile in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(profile.name)
                                Text("Watch-only account")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if profile.id == walletStore.selectedProfile?.id {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                            }
                        }
                    }
                    .onMove { source, destination in
                        if !walletStore.moveProfiles(from: source, to: destination, network: network) {
                            saveError = "The account order could not be saved. Unlock the device and try again."
                        }
                    }
                }
            }
            .alert("Account Order", isPresented: Binding(
                get: { saveError != nil }, set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) { saveError = nil }
            } message: {
                Text(saveError ?? "")
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Reorder Accounts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct TabsSettingsView: View {
    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        List {
            Section {
                ForEach(preferences.tabOrder) { tab in
                    Text(tab.title)
                }
                .onMove(perform: preferences.moveTabs)
            }
        }
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Tabs")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct OtherSettingsView: View {
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var priceService: PriceService

    var body: some View {
        Form {
            Section {
                Picker("Currency", selection: $preferences.secondaryCurrency) {
                    ForEach(SecondaryCurrency.allCases) { currency in
                        Text(currency.title).tag(currency)
                    }
                }
            } header: {
                Text("Secondary Currency")
            } footer: {
                Text("Price the displayed \(preferences.network.currencySymbol) balance in USD or BTC.")
            }

            Section {
                Picker("API", selection: $preferences.priceProvider) {
                    ForEach(PriceProviderChoice.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }

                LabeledContent("Active API") {
                    Text(priceService.activeProvider?.title ?? "Not available")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("API Status") {
                    priceStatus
                }

                if let lastUpdated = priceService.lastUpdated {
                    LabeledContent("Last Updated") {
                        Text(lastUpdated, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                }

                Button {
                    Task {
                        await priceService.refresh(preferences: preferences, force: true)
                    }
                } label: {
                    if priceService.state == .refreshing {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refreshing Price…")
                        }
                    } else {
                        Label("Refresh Price", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(priceService.state == .refreshing)
            } header: {
                Text("Price API")
            } footer: {
                if preferences.priceProvider == .automatic {
                    Text("Automatically uses the healthiest API, with CoinGecko and CoinPaprika as fallbacks.")
                } else {
                    Text("Use \(preferences.priceProvider.title) as the preferred API. Automatic fallback will remain available if it cannot be reached.")
                }
            }

            Section {
                Toggle(
                    "Show Converter in Wallet",
                    isOn: $preferences.showsCurrencyConverterInWallet
                )
            }
        }
        .navigationTitle("Currency")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await priceService.refresh(preferences: preferences)
        }
        .onChange(of: preferences.priceProvider) { _, _ in
            Task {
                await priceService.refresh(preferences: preferences, force: true)
            }
        }
    }

    @ViewBuilder
    private var priceStatus: some View {
        switch priceService.state {
        case .idle:
            Text("Disconnected")
                .foregroundStyle(.secondary)
        case .refreshing:
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Refreshing")
            }
            .foregroundStyle(.secondary)
        case .available:
            Text("Connected")
                .foregroundStyle(.green)
        case .failed:
            Text("Error")
                .foregroundStyle(.orange)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct SavedWalletSettingsView: View {
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @State private var pending: SavedWalletPreferences?

    private var retainedSettings: [SavedWalletPreferences] {
        let imported = Set(walletStore.profiles.map(\.stableIdentity))
        return preferences.savedWallets.filter { !imported.contains($0.id) }
    }

    var body: some View {
        List {
            if retainedSettings.isEmpty {
                Text("No settings for removed wallets.")
                    .foregroundStyle(.secondary)
            } else {
                Section {
                    ForEach(retainedSettings) { record in
                        Button(role: .destructive) {
                            pending = record
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.name)
                                Text(record.network == "testnet-10" ? "Testnet 10" : "Mainnet")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(String(record.id.prefix(12)))
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("Forget saved settings for \(record.name)")
                    }
                } footer: {
                    Text("Choose a removed wallet to forget its saved preferences. Its next import will use the default settings.")
                }
            }
        }
        .navigationTitle("Saved Wallet Settings")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Forget Saved Settings?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { record in
            Button("Forget Saved Settings", role: .destructive) {
                _ = preferences.forgetSavedSettings(identity: record.id)
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { record in
            Text("The next import of “\(record.name)” will use the default settings. This does not affect funds or vault records.")
        }
    }
}
