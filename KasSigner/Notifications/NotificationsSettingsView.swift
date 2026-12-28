import SwiftUI
import UIKit

struct NotificationsSettingsView: View {
    @EnvironmentObject private var settings: NotificationSettings

    var body: some View {
        List {
            Section {
                NavigationLink("Backend") { NotificationBackendView() }
                NavigationLink("Tracked Addresses") { NotificationAddressesView() }
                NavigationLink("Monitoring") { NotificationMonitoringView() }
                NavigationLink("Activity") { NotificationActivityView() }
            }
            if let error = settings.storageError {
                Section {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry") { settings.reload() }
                }
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NotificationBackendView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var backend: NotificationBackendClient
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @State private var deliveryReady = false
    @State private var command = ""
    @State private var setupError: String?
    @State private var showingSetup = false
    @State private var isCheckingConnection = false
    @State private var showingDisconnectConfirmation = false
    @State private var setupCode = ""
    @State private var showingScanner = false
    @State private var scanFeedback: QRScanFeedback = .idle

    private var isConfigured: Bool {
        !settings.configuration.backendURL.isEmpty && backend.isPaired
    }

    private var connectionStatus: (title: String, color: Color) {
        if backend.busy || isCheckingConnection { return ("Checking…", .orange) }
        if backend.error != nil { return ("Disconnected", .red) }
        if backend.status != nil { return ("Connected", .green) }
        return ("Not Checked", .orange)
    }

    var body: some View {
        List {
            if !settings.configuration.backendURL.isEmpty {
                Section("Connection") {
                    LabeledContent("Server", value: settings.configuration.backendURL)
                    LabeledContent("Status") {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(connectionStatus.color)
                                .frame(width: 8, height: 8)
                                .accessibilityHidden(true)
                            Text(connectionStatus.title)
                        }
                    }
                    if let checked = backend.lastConnectionCheck {
                        LabeledContent("Last Checked") {
                            Text(checked, format: .dateTime.hour().minute().second())
                                .monospacedDigit()
                        }
                    }
                    Button {
                        isCheckingConnection = true
                        Task {
                            await backend.perform("status", settings: settings)
                            isCheckingConnection = false
                        }
                    } label: {
                        HStack {
                            Text("Check Connection")
                            Spacer()
                            if isCheckingConnection {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(backend.busy || isCheckingConnection)
                    Button("Disconnect Backend", role: .destructive) {
                        showingDisconnectConfirmation = true
                    }
                    .confirmationDialog("Disconnect Backend?", isPresented: $showingDisconnectConfirmation,
                                        titleVisibility: .visible) {
                        Button("Disconnect Backend", role: .destructive) {
                            if backend.disconnect(settings: settings) {
                                showingSetup = false
                                isCheckingConnection = false
                                setupError = nil
                                setupCode = ""
                                showingScanner = false
                                scanFeedback = .idle
                                deliveryReady = false
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Monitoring will continue on your server.")
                    }
                }
            }
            if isConfigured {
                Section {
                    Button {
                        withAnimation(.snappy) { showingSetup.toggle() }
                    } label: {
                        HStack {
                            Text("Setup & Pairing")
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: showingSetup ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityValue(showingSetup ? "Expanded" : "Collapsed")
                }
            }
            if !isConfigured || showingSetup {
                setupCommandSection
            }
            NotificationDeliverySections { deliveryReady = $0 }
            if !isConfigured || showingSetup {
                NotificationBackendPairingSection(setupCode: $setupCode, deliveryReady: deliveryReady) {
                    scanFeedback = .idle
                    showingScanner = true
                }
            }
            if let error = setupError ?? backend.error {
                Section { Text(error).foregroundStyle(.secondary) }
            }
        }
        .sheet(isPresented: $showingScanner) {
            QRScannerView(feedback: scanFeedback,
                progressText: scanFeedback == .rejected ? "Scan a backend setup code" : nil,
                title: "Scan Backend", permissionMessage: "Allow camera access in Settings to scan your backend setup code.") { value in
                guard showingScanner else { return }
                do {
                    setupCode = try NotificationBackendClient.normalizedScannedPairingCode(value)
                    scanFeedback = .accepted
                    showingScanner = false
                } catch {
                    scanFeedback = .rejected
                }
            }
        }
        .navigationTitle("Backend")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .task {
            do { command = try NotificationBackendInstaller.command() }
            catch { setupError = error.localizedDescription }
        }
        .onChange(of: isConfigured) { _, configured in
            if configured { showingSetup = false }
        }
        .onChange(of: settings.configuration.backendURL) { _, _ in
            showingSetup = false
            setupCode = ""
            showingScanner = false
        }
    }

    private var setupCommandSection: some View {
        Section {
            if !command.isEmpty {
                ScrollView {
                    Text(command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)
            }
        } header: {
            HStack {
                Text("Setup Command")
                Spacer()
                Button {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": command]],
                        options: [.localOnly: false, .expirationDate: Date().addingTimeInterval(600)])
                    copyFeedbackCenter.show("Setup command copied")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.body)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .disabled(command.isEmpty)
                .accessibilityLabel("Copy Setup Command")
            }
            .textCase(nil)
        } footer: {
            Text("Run this command on the machine hosting the notification service, locally or over SSH.")
        }
    }
}

private struct NotificationBackendPairingSection: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var backend: NotificationBackendClient
    @Binding var setupCode: String
    let deliveryReady: Bool
    let onScan: () -> Void

    var body: some View {
        Section("Pairing") {
            Button("Scan Setup Code", action: onScan)
            SecureField("Setup Code", text: $setupCode)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
            Button("Connect Backend") {
                Task {
                    await backend.pair(code: setupCode, settings: settings)
                    if backend.error == nil {
                        setupCode = ""
                        await backend.perform("sync", settings: settings)
                    }
                }
            }
            .disabled(setupCode.isEmpty || !deliveryReady || backend.busy)
        }
    }
}

private struct NotificationDeliverySections: View {
    @EnvironmentObject private var settings: NotificationSettings
    @State private var server = ""
    @State private var topic = ""
    @EnvironmentObject private var backend: NotificationBackendClient
    @State private var validationError: String?
    @State private var testSent = false
    @State private var loaded = false
    let onReadinessChange: (Bool) -> Void

    private var isSaved: Bool {
        settings.configuration.hasValidDelivery && server == settings.configuration.ntfyServer
            && topic == settings.configuration.topic
    }

    var body: some View {
        Group {
            Section("ntfy") {
                TextField("Server", text: $server)
                    .keyboardType(.URL)
                TextField("Topic", text: $topic)
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Section {
                Button("Save") {
                    let cleaned = server.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleanedTopic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
                    var candidate = settings.configuration
                    candidate.ntfyServer = cleaned
                    candidate.topic = cleanedTopic
                    guard candidate.hasValidDelivery else {
                        validationError = "Enter an HTTPS server and a topic using letters, numbers, underscores, or hyphens."
                        return
                    }
                    server = cleaned
                    topic = cleanedTopic
                    settings.update {
                        $0.ntfyServer = cleaned
                        $0.topic = cleanedTopic
                    }
                    validationError = settings.storageError
                    testSent = false
                    if settings.storageError == nil, backend.isPaired,
                       !settings.configuration.backendURL.isEmpty {
                        Task { await backend.perform("saveDelivery", settings: settings) }
                    }
                }
                .disabled(backend.busy || (server == settings.configuration.ntfyServer
                    && topic == settings.configuration.topic && backend.error == nil))
                Button("Send Test Notification") {
                    Task {
                        await backend.perform("test", settings: settings)
                        testSent = backend.error == nil
                    }
                }
                .disabled(!backend.isPaired || backend.busy || settings.configuration.topic.isEmpty
                    || server != settings.configuration.ntfyServer || topic != settings.configuration.topic)
            }
            if testSent { Section { Text("Test notification sent").foregroundStyle(.secondary) } }
            if let validationError {
                Section { Text(validationError).foregroundStyle(.secondary) }
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            server = settings.configuration.ntfyServer
            topic = settings.configuration.topic
            onReadinessChange(isSaved)
        }
        .onChange(of: settings.configuration.backendURL) { _, url in
            guard url.isEmpty else { return }
            server = settings.configuration.ntfyServer
            topic = settings.configuration.topic
            validationError = nil
            testSent = false
            onReadinessChange(false)
        }
        .onChange(of: isSaved) { _, ready in onReadinessChange(ready) }
        .onChange(of: server) { _, _ in testSent = false }
        .onChange(of: topic) { _, _ in testSent = false }
    }
}

private struct NotificationMessageFormatView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @State private var format = NotificationMessageFormat()
    @State private var error: String?

    private var previewAddress: NotificationAddress? {
        settings.configuration.addresses.first(where: \.enabled) ?? settings.configuration.addresses.first
    }

    var body: some View {
        List {
            Section {
                TextField("Notification Title", text: $format.title)
                Picker("Decimal Places", selection: $format.decimalPlaces) {
                    Text("0").tag(0)
                    Text("1").tag(1)
                }
                Toggle("Show Total Balance", isOn: $format.showTotalBalance)
            }
            Section("Preview") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(format.title.isEmpty ? "KasSigner-iOS" : format.title)
                        .font(.headline)
                    Text(format.body(name: previewAddress.map { settings.configuration.notificationName(for: $0) } ?? "Entity X",
                        changeSompi: 2_550_000_000, balanceSompi: 100_000_000_000,
                        symbol: previewAddress?.network == "testnet-10" ? "TKAS" : "KAS"))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            if let error { Section { Text(error).foregroundStyle(.secondary) } }
        }
        .navigationTitle("Message Format")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    let title = format.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty, title.count <= 80,
                          title.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                        error = "Use a title of 1–80 characters on one line."
                        return
                    }
                    format.title = title
                    settings.update { $0.messageFormat = format }
                    error = settings.storageError
                }
                .disabled(format == settings.configuration.effectiveMessageFormat)
            }
        }
        .onAppear { format = settings.configuration.effectiveMessageFormat }
    }
}

private struct NotificationMonitoringView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var backend: NotificationBackendClient

    private func binding<Value>(_ keyPath: WritableKeyPath<NotificationConfiguration, Value>) -> Binding<Value> {
        Binding(get: { settings.configuration[keyPath: keyPath] }, set: { value in
            settings.update { $0[keyPath: keyPath] = value }
        })
    }

    var body: some View {
        List {
            Section {
                Toggle("Monitoring", isOn: binding(\.enabled))
                    .disabled(!backend.isPaired || settings.configuration.topic.isEmpty)
            }
            Section {
                Toggle("Incoming", isOn: binding(\.incoming))
                Toggle("Outgoing", isOn: binding(\.outgoing))
                Toggle("Self-Transfers", isOn: binding(\.selfTransfers))
            }
            Section {
                Picker("Check Interval", selection: binding(\.intervalSeconds)) {
                    Text("1 minute").tag(60)
                    Text("3 minutes").tag(180)
                    Text("5 minutes").tag(300)
                    Text("10 minutes").tag(600)
                    Text("15 minutes").tag(900)
                }
            }
        }
        .navigationTitle("Monitoring")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NotificationAddressesView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var backend: NotificationBackendClient
    @EnvironmentObject private var walletStore: WalletStore
    @State private var showingExternalAddress = false
    @State private var showingWalletNames = false
    @State private var showingRemoveAllConfirmation = false
    @State private var removalNetwork: KaspaNetwork?

    private var networkAddresses: [NotificationAddress] {
        settings.configuration.addresses.filter { $0.network == walletStore.activeNetwork.rawValue }
    }

    private var accountIDs: [String] {
        Array(Set(networkAddresses.map { $0.accountID ?? "" })).sorted {
            title(for: $0).localizedStandardCompare(title(for: $1)) == .orderedAscending
        }
    }

    private func title(for accountID: String) -> String {
        if let profile = walletStore.profiles.first(where: { $0.stableIdentity == accountID }) {
            return profile.name
        }
        return settings.configuration.accounts.first { $0.id == accountID }?.name ?? "External Addresses"
    }

    private func addresses(for accountID: String) -> [NotificationAddress] {
        networkAddresses.filter { ($0.accountID ?? "") == accountID }
    }

    var body: some View {
        List {
            if networkAddresses.isEmpty {
                Section {
                    Text("No tracked addresses").foregroundStyle(.secondary)
                }
            }
            ForEach(accountIDs, id: \.self) { accountID in
                let entries = addresses(for: accountID)
                Section {
                    ForEach(entries) { address in
                        let readiness = backend.readiness(for: address, configuration: settings.configuration)
                        NavigationLink {
                            NotificationAddressEditor(addressID: address.id)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(alignment: .firstTextBaseline, spacing: 12) {
                                    Text(address.label.isEmpty ? "Address" : address.label)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    HStack(spacing: 4) {
                                        Image(systemName: readiness == .ready ? "checkmark.circle.fill" : (address.enabled ? "clock.fill" : "pause.circle.fill"))
                                        Text(readiness == .ready ? "Tracking" : readiness.title)
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(readiness == .ready ? Color.green : (address.enabled ? Color.orange : Color.secondary))
                                    .fixedSize(horizontal: true, vertical: false)
                                }
                                Text(address.address)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .onDelete { offsets in
                        for id in offsets.map({ entries[$0].id }) {
                            settings.removeAddress(id: id)
                        }
                    }
                } header: {
                    Text(title(for: accountID))
                }
            }
            Section {
                NavigationLink("Message Format") { NotificationMessageFormatView() }
            }
        }
        .navigationTitle("Addresses")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Remove all tracked addresses on \(walletStore.activeNetwork.title)?", isPresented: $showingRemoveAllConfirmation,
                            titleVisibility: .visible) {
            Button("Remove All", role: .destructive) {
                guard let removalNetwork, removalNetwork == walletStore.activeNetwork else { return }
                settings.removeAllAddresses(network: removalNetwork)
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: walletStore.activeNetwork) { _, _ in
            showingRemoveAllConfirmation = false
            removalNetwork = nil
        }
        .task(id: settings.configuration) { await backend.refreshAddressReadiness(settings: settings) }
        .refreshable { await backend.perform("status", settings: settings) }
        .sheet(isPresented: $showingExternalAddress) {
            NavigationStack { NotificationExternalAddressView() }
        }
        .navigationDestination(isPresented: $showingWalletNames) {
            NotificationWalletNamesView()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Add External Address") { showingExternalAddress = true }
                    Button("Wallet Names") { showingWalletNames = true }
                    Divider()
                    Button("Track All") { settings.setAllTracking(true, network: walletStore.activeNetwork) }
                        .disabled(!networkAddresses.contains { !$0.enabled })
                    Button("Pause All") { settings.setAllTracking(false, network: walletStore.activeNetwork) }
                        .disabled(!networkAddresses.contains { $0.enabled })
                    Button("Remove All", role: .destructive) {
                        removalNetwork = walletStore.activeNetwork
                        showingRemoveAllConfirmation = true
                    }
                        .disabled(networkAddresses.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Tracking Options")
            }
        }
    }
}

private struct NotificationExternalAddressView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var engine: KasSignerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var saving = false
    @State private var error: String?
    @State private var addTask: Task<Void, Never>?

    var body: some View {
        List {
            Section {
                TextField("Name", text: $name)
                TextField("Address", text: $address, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            }
            if let error { Section { Text(error).foregroundStyle(.secondary) } }
        }
        .navigationTitle("External Address")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onDisappear { addTask?.cancel() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { addTask = Task { await add() } }
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func add() async {
        guard !saving else { return }
        guard name.count <= 60 else { error = "Use a name of up to 60 characters."; return }
        saving = true
        defer { saving = false }
        do {
            let result = try await engine.validateAddress(address.trimmingCharacters(in: .whitespacesAndNewlines))
            try Task.checkCancellation()
            guard result.valid, let network = result.network, KaspaNetwork(rawValue: network) != nil else {
                error = result.reason ?? "Enter a Mainnet or Testnet 10 Kaspa address."
                return
            }
            let normalized = result.normalized ?? address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard settings.addExternalAddress(address: normalized, network: network, name: name) else {
                error = settings.storageError ?? "This address is already listed."
                return
            }
            dismiss()
        } catch is CancellationError { return }
        catch { self.error = error.localizedDescription }
    }
}

private struct NotificationWalletNamesView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var walletStore: WalletStore

    private var accounts: [NotificationAccount] {
        var result = Dictionary(uniqueKeysWithValues: settings.configuration.accounts.map { ($0.id, $0) })
        for profile in walletStore.profiles {
            var account = result[profile.stableIdentity] ?? NotificationAccount(id: profile.stableIdentity,
                name: profile.name, network: profile.network)
            account.name = profile.name
            result[account.id] = account
        }
        return result.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        List {
            ForEach(KaspaNetwork.allCases) { network in
                let entries = accounts.filter { $0.network == network.rawValue }
                if !entries.isEmpty {
                    Section(network.title) {
                        ForEach(entries) { account in
                            NavigationLink {
                                NotificationWalletNameEditor(account: account)
                            } label: {
                                HStack {
                                    Text(account.name)
                                    Spacer()
                                    Text(account.notificationName ?? "Address labels")
                                        .foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }
                    }
                }
            }
            if accounts.isEmpty {
                Section { Text("No wallets").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Wallet Names")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct NotificationWalletNameEditor: View {
    let account: NotificationAccount
    @EnvironmentObject private var settings: NotificationSettings
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""

    var body: some View {
        List {
            Section {
                TextField("Notification Name", text: $name)
            } footer: {
                Text("Used for this wallet’s tracked addresses.")
            }
            if let error = settings.storageError {
                Section { Text(error).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(account.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    settings.setWalletNotificationName(name, account: account)
                    if settings.storageError == nil { dismiss() }
                }
                .disabled(name.count > 60 || name == (account.notificationName ?? ""))
            }
        }
        .onAppear { name = account.notificationName ?? "" }
    }
}

private struct NotificationAddressEditor: View {
    let addressID: UUID
    @EnvironmentObject private var backend: NotificationBackendClient
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var notificationName = ""
    @State private var showingRemove = false

    private var entry: NotificationAddress? {
        settings.configuration.addresses.first { $0.id == addressID }
    }

    var body: some View {
        List {
            if let entry {
                Section {
                    TextField("Label", text: $label)
                        .onSubmit { saveDetails() }
                    LabeledContent("Notification Name") {
                        TextField(settings.configuration.walletNotificationName(for: entry) ?? "Address label", text: $notificationName)
                            .multilineTextAlignment(.trailing)
                            .onSubmit { saveDetails() }
                    }
                    LabeledContent("Network", value: KaspaNetwork(rawValue: entry.network)?.title ?? entry.network)
                }
                Section("Address") {
                    Text(entry.address)
                        .font(.body.monospaced()).textSelection(.enabled)
                    Button("Copy Address") {
                        PrivatePasteboard.copy(entry.address)
                        copyFeedbackCenter.showCopied(entry.address)
                    }
                }
                Section {
                    Toggle("Track Address", isOn: Binding(
                        get: { self.entry?.enabled ?? false },
                        set: { value in
                            settings.setTracking(value, addressID: addressID)
                            if !value, settings.storageError == nil, self.entry == nil { dismiss() }
                        }
                    ))
                    LabeledContent("Readiness", value: backend.readiness(for: entry, configuration: settings.configuration).title)
                }
                Section {
                    Button("Remove Address", role: .destructive) { showingRemove = true }
                }
            }
            if let error = settings.storageError {
                Section { Text(error).foregroundStyle(.secondary) }
            }
        }
        .confirmationDialog("Remove this tracked address?", isPresented: $showingRemove, titleVisibility: .visible) {
            Button("Remove Address", role: .destructive) {
                settings.removeAddress(id: addressID)
                if settings.storageError == nil { dismiss() }
            }
        }
        .navigationTitle("Tracked Address")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: settings.configuration) { await backend.refreshAddressReadiness(settings: settings) }
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { saveDetails() }
                    .disabled((label == entry?.label && notificationName == (entry?.notificationName ?? ""))
                        || label.count > 120 || notificationName.count > 60)
            }
        }
        .onAppear {
            label = entry?.label ?? ""
            notificationName = entry?.notificationName ?? ""
        }
    }

    private func saveDetails() {
        guard label.count <= 120, notificationName.count <= 60 else { return }
        settings.update { config in
            if let index = config.addresses.firstIndex(where: { $0.id == addressID }) {
                config.addresses[index].label = label.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = NotificationMessageFormat.singleLine(notificationName)
                config.addresses[index].notificationName = name.isEmpty ? nil : name
            }
        }
        if settings.storageError == nil { dismiss() }
    }
}

private struct NotificationActivityView: View {
    @EnvironmentObject private var settings: NotificationSettings
    @EnvironmentObject private var backend: NotificationBackendClient

    var body: some View {
        List {
            Section {
                LabeledContent("Configuration", value: backend.synchronizedConfiguration == settings.configuration ? "Synchronized" : "Pending synchronization")
                if let status = backend.status {
                    LabeledContent("Monitoring", value: status.enabled ? "On" : "Off")
                    LabeledContent("Pending Alerts", value: String(status.pending))
                    if status.lastCheck > 0 {
                        LabeledContent("Last Check") {
                            Text(Date(timeIntervalSince1970: Double(status.lastCheck)), style: .relative)
                        }
                    }
                    if status.nextCheck > 0 {
                        LabeledContent("Next Check") {
                            Text(Date(timeIntervalSince1970: Double(status.nextCheck)), style: .time)
                        }
                    }
                }
            }
            Section {
                Button("Refresh Status") { Task { await backend.perform("status", settings: settings) } }
                Button("Synchronize Settings") { Task { await backend.perform("sync", settings: settings, force: true) } }
                Button("Check Now") { Task { await backend.perform("check", settings: settings) } }
                    .disabled(backend.status?.enabled != true)
            }
            .disabled(!backend.isPaired || backend.busy)
            if let error = backend.error ?? backend.status?.error {
                Section("Last Error") {
                    Text(error).foregroundStyle(.secondary)
                    if let deliveryError = backend.status?.deliveryError, deliveryError != error {
                        Text(deliveryError).foregroundStyle(.secondary)
                    }
                }
            }
            if let entries = backend.status?.logs, !entries.isEmpty {
                Section("Recent Activity") {
                    ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.message)
                            Text(Date(timeIntervalSince1970: Double(entry.time)), style: .time)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await backend.perform("status", settings: settings) }
        .task {
            guard backend.isPaired else { return }
            await backend.perform("status", settings: settings)
        }
    }
}
