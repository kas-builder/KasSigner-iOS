import SwiftUI
import UniformTypeIdentifiers

struct ActivityView: View {
    let onRetryInitialHistory: () async -> Void

    private struct ExportAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var liveRPCService: KaspaLiveRPCService
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var priceService: PriceService
    @Environment(\.openURL) private var openURL

    @State private var editingLabelTransactionID: String?
    @State private var draftLabel = ""
    @State private var isLabelEditorPresented = false
    @State private var historicalUSDPrices: [HistoricalPricePoint] = []
    @State private var showingCSVFileExporter = false
    @State private var csvExportDocument: PortfolioCSVDocument?
    @State private var csvExportFileName = "KasSigner-Wallet-Transactions"
    @State private var csvExportAlert: ExportAlert?
    @State private var isPreparingCSVExport = false
    @State private var liveSinkBlueScore: UInt64?
    @State private var cachedTransactions: [WalletTransaction] = []

    @FocusState private var labelEditorFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if walletStore.selectedProfile == nil {
                    ContentUnavailableView(
                        "No Transactions",
                        systemImage: "clock.arrow.circlepath"
                    )
                } else {
                    GeometryReader { proxy in
                        if isInitialHistoryPending {
                            transactionScrollView(height: proxy.size.height)
                        } else {
                            transactionScrollView(height: proxy.size.height)
                                .refreshable {
                                    await refreshHistory(force: true)
                                }
                        }
                    }
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Transactions")
            .toolbar {
                if walletStore.selectedProfile != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Check Full History") {
                                Task { await refreshHistory(force: true, fullHistory: true) }
                            }
                            .disabled(syncService.isRefreshingTransactionHistory)
                            Button {
                                Task { await beginCSVExport() }
                            } label: {
                                Label("Export Transactions", systemImage: "square.and.arrow.down")
                            }
                            .disabled(transactions.isEmpty || isPreparingCSVExport)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                        .accessibilityLabel("Transaction Actions")
                    }
                }
            }
            .task(id: walletStore.selectedProfileID) {
                guard let profileID = walletStore.selectedProfileID else { return }
                walletStore.reloadCachedTransactions(profileID: profileID)
                if let profile = walletStore.selectedProfile {
                    syncService.scheduleCoinbaseClassification(profile: profile, walletStore: walletStore)
                }
                if let profile = walletStore.selectedProfile {
                    await syncService.refresh(
                        .init(reason: .historyScreen, work: [.confirmationScore], force: false),
                        profile: profile, walletStore: walletStore, engine: engine, preferences: preferences
                    )
                }
                if let profile = walletStore.selectedProfile {
                    await syncService.reconcilePendingTransactions(profile: profile, walletStore: walletStore)
                }
            }
            .task {
                await priceService.refresh(preferences: preferences)
            }
            .task(id: historicalPriceRequestID) {
                await loadHistoricalUSDPrices()
            }
            .onAppear {
                liveSinkBlueScore = nil
                coinControlStore.activate(profile: walletStore.selectedProfile)
                refreshCachedTransactions()
            }
            .onChange(of: walletStore.selectedProfileID) { _, newValue in
                liveSinkBlueScore = nil
                dismissLabelEditor()
                coinControlStore.activate(profile: walletStore.selectedProfile)
                refreshCachedTransactions()
            }
            .onChange(of: walletStore.transactionRevision) { _, _ in
                refreshCachedTransactions()
            }
            .onChange(of: walletStore.selectedProfile?.requiresInitialHistorySync) { _, _ in
                refreshCachedTransactions()
            }
            .onReceive(liveRPCService.sinkBlueScorePublisher) { score in
                updateLiveBlueScore(score)
            }
            .overlay {
                if isLabelEditorPresented,
                   let transactionID = editingLabelTransactionID {
                    labelEditorOverlay(forTransactionID: transactionID)
                }
            }
        }
        .fileExporter(
            isPresented: $showingCSVFileExporter,
            document: csvExportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: csvExportFileName
        ) { result in
            handleCSVExport(result)
        }
        .alert(item: $csvExportAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private var transactions: [WalletTransaction] {
        let score = [liveSinkBlueScore, syncService.virtualBlueScore].compactMap { $0 }.max()
        return cachedTransactions.filter { $0.isVisibleInTransactionHistory(currentBlueScore: score) }
    }

    private func refreshCachedTransactions() {
        guard let profile = walletStore.selectedProfile,
              !profile.requiresInitialHistorySync else {
            cachedTransactions = []
            return
        }
        let profileID = profile.id
        let pending = walletStore.pendingTransactions.filter {
            $0.profileID == profileID
        }
        let pendingIDs = Set(pending.map { $0.transactionID.lowercased() })
        let history = walletStore.transactions.filter {
            $0.profileID == profileID
                && !pendingIDs.contains($0.transactionID.lowercased())
        }
        cachedTransactions = (pending + history)
            .sorted { $0.broadcastAt > $1.broadcastAt }
    }

    private func transactionScrollView(height: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 12) {
                if isShowingTransactionSync {
                    transactionHistorySyncView
                } else if let error = walletStore.selectedProfileID.flatMap({ walletStore.transactionPersistenceErrors[$0] }) ?? syncService.transactionHistoryError ?? syncService.targetedReconciliationError {
                    transactionHistoryErrorView(error)
                }

                if transactions.isEmpty,
                   !isShowingTransactionSync,
                   !isInitialHistoryPending {
                    ContentUnavailableView {
                        Label("No Transactions", systemImage: "clock.arrow.circlepath")
                    } description: {
                        Text(emptyDescription)
                    }
                    .frame(maxWidth: .infinity, minHeight: height)
                } else if !transactions.isEmpty {
                    LazyVStack(spacing: 12) {
                        ForEach(transactions) { transaction in
                            transactionCard(transaction)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 24)
                }
            }
            .padding(.top, 8)
        }
    }

    private func updateLiveBlueScore(_ score: UInt64?) {
        liveSinkBlueScore = score
        if let score {
            syncService.observeVirtualBlueScore(score)
        }
    }

    private var emptyDescription: String {
        if let error = syncService.transactionHistoryError {
            return error
        }
        if syncService.isRefreshingTransactionHistory {
            return "Looking for wallet activity…"
        }
        return "Incoming and outgoing transactions will appear here after synchronization."
    }

    private var isSynchronizingCurrentWallet: Bool {
        syncService.transactionHistoryProgress?.profileID
            == walletStore.selectedProfileID
    }

    private var isInitialHistoryPending: Bool {
        walletStore.selectedProfile?.requiresInitialHistorySync == true
    }

    private var isShowingTransactionSync: Bool {
        isSynchronizingCurrentWallet
            || (isInitialHistoryPending && syncService.transactionHistoryError == nil)
    }

    private var transactionHistorySyncView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                Image(systemName: "clock.arrow.circlepath")
                    .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))
                Text("Synchronizing transactions")
                    .font(.headline)
            }

            ProgressView(value: syncService.transactionHistoryProgress?.fraction ?? 0)
                .progressViewStyle(.linear)
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))

            Text(
                syncService.transactionHistoryProgress?.detail
                    ?? "0 transactions loaded"
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 14)
        .accessibilityElement(children: .combine)
    }

    private func transactionHistoryErrorView(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 4) {
                Text("Transaction synchronization paused")
                    .font(.headline)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if isInitialHistoryPending {
                    Button("Retry transaction sync") {
                        Task { await refreshHistory(force: true) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 14)
    }

    private var historicalPriceRequestID: String {
        let profileID = walletStore.selectedProfileID?.uuidString ?? "none"
        guard let oldestTimestamp = transactions.map(\.broadcastAt).min() else {
            return profileID + ":empty"
        }
        return profileID + ":" + String(Int(oldestTimestamp.timeIntervalSince1970))
    }

    private func loadHistoricalUSDPrices() async {
        guard let oldestTimestamp = transactions.map(\.broadcastAt).min() else {
            historicalUSDPrices = []
            return
        }

        let elapsedDays = Calendar.current.dateComponents(
            [.day],
            from: oldestTimestamp,
            to: Date()
        ).day ?? 1
        let prices = try? await priceService.historicalUSDPrices(
            days: String(max(1, elapsedDays + 1))
        )

        guard !Task.isCancelled else { return }
        historicalUSDPrices = prices ?? []
    }

    private func refreshHistory(force: Bool, fullHistory: Bool = false) async {
        guard let profile = walletStore.selectedProfile else { return }
        if profile.requiresInitialHistorySync {
            await onRetryInitialHistory()
            return
        }
        let profileID = profile.id

        // Always display this wallet's durable cache immediately. The indexed
        // history service can trail the node, especially just after broadcast.
        walletStore.reloadCachedTransactions(profileID: profileID)

        if force {
            let previousUTXOs = syncService.snapshot?.utxos ?? []
            let previousOutpoints = Set(previousUTXOs.map(\.id))
            let refreshResult = await syncService.refresh(
                .init(reason: .manual, work: [.wallet]),
                profile: profile,
                walletStore: walletStore,
                engine: engine,
                preferences: preferences
            )

            guard !Task.isCancelled,
                  walletStore.selectedProfileID == profileID,
                  let completedSnapshot = syncService.completedWalletSnapshot(from: refreshResult,
                      walletStore: walletStore, preferences: preferences) else { return }

            let currentUTXOs = completedSnapshot.utxos
            let currentOutpoints = Set(currentUTXOs.map(\.id))
            let removedOutpoints = previousOutpoints.subtracting(currentOutpoints)
            let addedUTXOs = currentUTXOs.filter {
                !previousOutpoints.contains($0.id)
            }
            if removedOutpoints.isEmpty {
                walletStore.recordObservedUTXOTransactions(
                    profileID: profileID,
                    addedUTXOs: addedUTXOs
                )
            }
            let currentProfile = walletStore.profiles.first(where: { $0.id == profileID })
                ?? profile
            // Persist the node delta before any cancellable indexer/hint lookup.
            syncService.saveTargetedReconciliation(
                ids: addedUTXOs.map(\.txID), outpoints: removedOutpoints,
                profile: currentProfile, walletStore: walletStore
            )
            let context = syncService.refreshContext(profile: currentProfile, preferences: preferences)
            await syncService.reconcilePendingTransactions(
                profile: currentProfile,
                walletStore: walletStore,
                force: force
            )
            guard let context,
                  syncService.isCurrent(context, walletStore: walletStore, preferences: preferences) else { return }
            await syncService.reconcileTransactionIDs(
                addedUTXOs.map(\.txID),
                profile: currentProfile,
                walletStore: walletStore
            )
            if !removedOutpoints.isEmpty {
                let spentAddresses = (try? await engine.addressesOwningUTXOs(
                    previousUTXOs.filter { removedOutpoints.contains($0.id) },
                    profile: currentProfile
                )) ?? []
                guard syncService.isCurrent(context, walletStore: walletStore, preferences: preferences) else { return }
                await syncService.reconcileRecentOutgoingTransactions(
                    removedOutpointIDs: removedOutpoints,
                    addresses: spentAddresses,
                    profile: currentProfile,
                    walletStore: walletStore
                )
            }
            await syncService.reconcileRecentOutgoingTransactions(
                addresses: [],
                profile: currentProfile,
                walletStore: walletStore
            )
            await syncService.reconcileTransactionsObservedByOtherWallets(
                profile: currentProfile,
                walletStore: walletStore
            )
        }

        await syncService.refresh(
            .init(reason: force ? .manual : .historyScreen, work: [.transactionHistory],
                  forceTransactionHistory: force, historyMode: fullHistory ? .full : .incremental),
            profile: profile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        guard !Task.isCancelled,
              walletStore.selectedProfileID == profileID else { return }
        await syncService.refresh(
            .init(reason: force ? .manual : .historyScreen, work: [.confirmationScore], force: force),
            profile: profile, walletStore: walletStore, engine: engine, preferences: preferences
        )
        walletStore.reloadCachedTransactions(profileID: profileID)
        syncService.completeTransactionHistoryReconciliation(
            profileID: profileID,
            walletStore: walletStore
        )
    }

    private func beginCSVExport() async {
        guard !isPreparingCSVExport,
              let profile = walletStore.selectedProfile else { return }

        let walletTransactions = transactions
        guard !walletTransactions.isEmpty else {
            csvExportAlert = ExportAlert(
                title: "Nothing to Export",
                message: "This wallet does not have any transactions to export."
            )
            return
        }

        isPreparingCSVExport = true
        defer { isPreparingCSVExport = false }

        await priceService.refresh(preferences: preferences)

        let now = Date()
        let oldestTimestamp = walletTransactions.map(\.broadcastAt).min() ?? now
        let elapsedDays = Calendar.current.dateComponents(
            [.day],
            from: oldestTimestamp,
            to: now
        ).day ?? 1
        let prices = try? await priceService.historicalUSDPrices(
            days: String(max(1, elapsedDays + 1))
        )

        guard !Task.isCancelled,
              walletStore.selectedProfile?.id == profile.id else { return }

        let historicalPrices = prices ?? historicalUSDPrices
        let livePrice = priceService.price(for: .usd)
        var records: [WalletTransactionCSVRecord] = []
        records.reserveCapacity(walletTransactions.count)

        for transaction in walletTransactions {
            guard let price = PortfolioTransactionPriceResolver.automaticPrice(
                at: transaction.broadcastAt,
                now: now,
                livePrice: livePrice,
                historicalPrices: historicalPrices
            ) else {
                csvExportAlert = ExportAlert(
                    title: "Unable to Export Transactions",
                    message: "Historical USD pricing is unavailable for one or more transactions. Please try again when price data is available."
                )
                return
            }

            records.append(
                WalletTransactionCSVRecord(
                    timestamp: transaction.broadcastAt,
                    kind: transaction.kind,
                    priceUSD: price,
                    amountKas: Double(transaction.amountSompi) / 100_000_000,
                    notes: coinControlStore.label(forTransactionID: transaction.transactionID)
                )
            )
        }

        csvExportDocument = WalletTransactionCSVExporter.document(records: records)
        csvExportFileName = WalletTransactionCSVExporter.suggestedFileName(walletName: profile.name)
        showingCSVFileExporter = true
    }

    private func handleCSVExport(_ result: Result<URL, Error>) {
        defer { csvExportDocument = nil }
        switch result {
        case .success(let url):
            csvExportAlert = ExportAlert(
                title: "Export Complete",
                message: "Saved \(url.lastPathComponent) to Files."
            )
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                csvExportAlert = ExportAlert(
                    title: "Unable to Export Transactions",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func transactionCard(_ transaction: WalletTransaction) -> some View {
        let label = coinControlStore.label(forTransactionID: transaction.transactionID)

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 5) {
                        if transaction.kind == .internalTransfer {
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

                        Text(amountText(transaction))
                            .font(.body.weight(.regular).monospacedDigit())
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .allowsTightening(true)
                            .foregroundStyle(.primary)
                    }

                    if let usdValue = usdValueText(transaction) {
                        Text(usdValue)
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    statusLabel(transaction)

                    Text(transaction.broadcastAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            recipientRow(transaction)

            Divider()
                .opacity(0.45)

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Transaction ID")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Spacer()
                }

                Button {
                    openURL(preferences.explorer.transactionURL(transaction.transactionID, network: preferences.network))
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Text(transaction.transactionID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Image(systemName: "arrow.up.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 2)
                    }
                }
                .buttonStyle(SubtlePressButtonStyle())
                .accessibilityHint("Opens this transaction in the selected block explorer")
            }

            Divider()

            HStack(alignment: .center, spacing: 8) {
                Text("Label")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .leading)

                Button {
                    beginEditingLabel(for: transaction)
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

            VStack(spacing: 0) {
                Divider()
                    .opacity(0.45)

                NavigationLink {
                    graphDestination(for: transaction)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "point.3.connected.trianglepath.dotted")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 22)

                        Text("View transaction graph")
                            .font(.body.weight(.regular))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .padding(.top, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SubtlePressButtonStyle())
                .accessibilityHint("Opens a visual map of transaction inputs and outputs")
            }
        }
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    @ViewBuilder
    private func recipientRow(_ transaction: WalletTransaction) -> some View {
        let text = "\(transaction.direction == .sent ? "To" : "From"): \(transaction.destination)"

        if isExplorerAddress(transaction.destination) {
            Button {
                openURL(preferences.explorer.addressURL(transaction.destination, network: preferences.network))
            } label: {
                recipientText(text)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens this address in the selected block explorer")
        } else {
            recipientText(text)
        }
    }

    private func recipientText(_ text: String) -> some View {
        Text(text)
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func isExplorerAddress(_ value: String) -> Bool {
        let normalized = value.lowercased()
        return (normalized.hasPrefix("kaspa:") || normalized.hasPrefix("kaspatest:"))
            && !value.contains(where: \Character.isWhitespace)
    }

    private func statusLabel(
        _ transaction: WalletTransaction
    ) -> some View {
        let currentBlueScore = [
            liveSinkBlueScore,
            syncService.virtualBlueScore
        ]
            .compactMap { $0 }
            .max()
        let presentation = transaction.confirmationPresentation(
            currentBlueScore: currentBlueScore
        )

        let text: String
        let color: Color
        switch presentation {
        case .notAccepted:
            text = "Not accepted"
            color = .red
        case .checking:
            text = "Checking confirmations…"
            color = .secondary
        case .count(let count):
            text = "\(count) confirmations"
            color = .primary
        case .confirmed:
            text = "Confirmed"
            color = Color(red: 0.18, green: 0.68, blue: 0.62)
        }

        return Text(text)
            .font(
                presentation == .confirmed || presentation == .notAccepted
                    ? .body.weight(.semibold)
                    : .subheadline.weight(.regular)
            )
            .monospacedDigit()
            .foregroundStyle(color)
    }

    private func beginEditingLabel(for transaction: WalletTransaction) {
        draftLabel = coinControlStore.label(forTransactionID: transaction.transactionID)
        editingLabelTransactionID = transaction.transactionID
        isLabelEditorPresented = true

        Task { @MainActor in
            await Task.yield()
            labelEditorFocused = true
        }
    }

    private func dismissLabelEditor() {
        labelEditorFocused = false
        isLabelEditorPresented = false
        editingLabelTransactionID = nil
        draftLabel = ""
    }

    private func saveLabel(forTransactionID transactionID: String) {
        coinControlStore.setLabel(draftLabel, forTransactionID: transactionID)
        dismissLabelEditor()
    }

    private func labelEditorOverlay(forTransactionID transactionID: String) -> some View {
        ZStack {
            Color.black.opacity(0.30)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                Text(coinControlStore.label(forTransactionID: transactionID).isEmpty ? "Add Label" : "Edit Label")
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
                        saveLabel(forTransactionID: transactionID)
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

    private func directionIcon(_ direction: WalletTransactionDirection) -> String {
        direction == .sent ? "arrow.up.right" : "arrow.down.left"
    }

    @ViewBuilder
    private func graphDestination(for transaction: WalletTransaction) -> some View {
        if let profile = walletStore.profiles.first(where: {
            $0.id == transaction.profileID
        }) {
            TransactionGraphDetailView(
                transaction: transaction,
                profile: profile
            )
        } else {
            ContentUnavailableView(
                "Wallet Unavailable",
                systemImage: "wallet.pass"
            )
        }
    }

    private func directionColor(_ direction: WalletTransactionDirection) -> Color {
        direction == .sent ? .orange : .green
    }

    private func amountText(_ transaction: WalletTransaction) -> String {
        let prefix: String
        switch transaction.kind {
        case .sent: prefix = "−"
        case .received: prefix = "+"
        case .internalTransfer: prefix = ""
        }
        return prefix + formatKas(transaction.amountSompi)
    }

    private func usdValueText(_ transaction: WalletTransaction) -> String? {
        let kas = Double(transaction.amountSompi) / 100_000_000
        guard let price = PortfolioTransactionPriceResolver.automaticPrice(
            at: transaction.broadcastAt,
            now: Date(),
            livePrice: priceService.price(for: .usd),
            historicalPrices: historicalUSDPrices
        ) else {
            return nil
        }
        let value = kas * price
        return value.formatted(
            .currency(code: "USD")
                .precision(.fractionLength(2))
        )
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasBalanceFormatter.string(
            fromSompi: sompi,
            decimalPlaces: preferences.kasBalanceDecimalPlaces
        ) + " \(preferences.network.currencySymbol)"
    }
}

private struct TransactionGraphPDFDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.pdf] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct TransactionGraphDetailView: View {
    let transaction: WalletTransaction
    let profile: WalletProfile

    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var graph: TransactionGraphDetails?
    @State private var loadError: String?
    @State private var isLoading = true
    @State private var isGraphExpanded = false
    @State private var graphCardWidth: CGFloat = 0
    @State private var pdfExportDocument: TransactionGraphPDFDocument?
    @State private var pdfExportFileName = "KasSigner-Transaction-Graph"
    @State private var showingPDFFileExporter = false
    @State private var showingPDFExportSuccess = false
    @State private var pdfExportSuccessMessage = ""
    @State private var showingPDFExportError = false
    @State private var pdfExportErrorMessage = "The graph could not be made into a PDF."

    private var walletAddresses: Set<String> {
        Set((profile.receiveAddresses + profile.changeAddresses).map { $0.lowercased() })
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                graphContent
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Transaction Graph")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        beginPDFExport()
                    } label: {
                        Label("Save Graph as PDF", systemImage: "square.and.arrow.down")
                    }
                    .disabled(isLoading || graph == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                .accessibilityLabel("Transaction Graph Actions")
            }
        }
        .task(id: transaction.transactionID) {
            await loadGraph()
        }
        .fileExporter(
            isPresented: $showingPDFFileExporter,
            document: pdfExportDocument,
            contentType: .pdf,
            defaultFilename: pdfExportFileName
        ) { result in
            pdfExportDocument = nil
            switch result {
            case .success(let url):
                pdfExportSuccessMessage = "Saved \(url.lastPathComponent) to Files."
                showingPDFExportSuccess = true
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError {
                    pdfExportErrorMessage = error.localizedDescription
                    showingPDFExportError = true
                }
            }
        }
        .alert("Export Complete", isPresented: $showingPDFExportSuccess) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pdfExportSuccessMessage)
        }
        .alert("Unable to Save PDF", isPresented: $showingPDFExportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(pdfExportErrorMessage)
        }
    }

    @ViewBuilder
    private var graphContent: some View {
        if isLoading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading transaction graph…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        } else if let graph {
            TransactionFlowGraphView(
                graph: graph,
                isExpanded: $isGraphExpanded,
                walletAddresses: walletAddresses,
                showsGraphColors: preferences.showsGraphColors
            )
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    graphCardWidth = width
                }
        } else {
            ContentUnavailableView {
                Label("Graph Unavailable", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError ?? "The transaction details could not be loaded.")
            } actions: {
                Button("Try Again") {
                    Task { await loadGraph() }
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, minHeight: 220)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        }
    }

    @MainActor
    private func loadGraph() async {
        isLoading = true
        loadError = nil
        do {
            graph = try await syncService.transactionGraph(
                transactionID: transaction.transactionID,
                profile: profile
            )
        } catch {
            graph = nil
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    @MainActor
    private func beginPDFExport() {
        guard let graph else { return }
        let exportWidth = graphCardWidth > 0
            ? graphCardWidth
            : max(280, UIScreen.main.bounds.width - 28)

        let card = TransactionFlowGraphView(
            graph: graph,
            isExpanded: .constant(isGraphExpanded),
            squareCorners: true,
            showsTransactionID: false,
            walletAddresses: walletAddresses,
            showsGraphColors: preferences.showsGraphColors
        )
        .environmentObject(preferences)
        .environment(\.colorScheme, colorScheme)
        .environment(\.dynamicTypeSize, dynamicTypeSize)
        .frame(width: exportWidth)

        let sizingController = UIHostingController(rootView: card)
        let measuredHeight = ceil(sizingController.sizeThatFits(
            in: CGSize(width: exportWidth, height: 100_000)
        ).height)
        guard measuredHeight.isFinite, measuredHeight > 0 else {
            pdfExportErrorMessage = "The graph could not be sized for a PDF. Please try again."
            showingPDFExportError = true
            return
        }

        let imageRenderer = ImageRenderer(content: card)
        imageRenderer.proposedSize = ProposedViewSize(
            width: exportWidth,
            height: measuredHeight
        )

        var pdfData: Data?
        imageRenderer.render { size, draw in
            guard size.width > 0, size.height > 0 else { return }
            let contentPageHeight = min(size.height, 12_000)
            let pageBounds = CGRect(x: 0, y: 0, width: size.width, height: contentPageHeight)
            let pdfRenderer = UIGraphicsPDFRenderer(bounds: pageBounds)
            pdfData = pdfRenderer.pdfData { context in
                var offset: CGFloat = 0
                while offset < size.height {
                    let pageHeight = min(contentPageHeight, size.height - offset)
                    let pageRect = CGRect(x: 0, y: 0, width: size.width, height: pageHeight)
                    context.beginPage(withBounds: pageRect, pageInfo: [:])
                    context.cgContext.setFillColor(
                        (colorScheme == .dark ? UIColor.black : UIColor.systemGroupedBackground).cgColor
                    )
                    context.cgContext.fill(pageRect)
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: pageRect)
                    context.cgContext.translateBy(x: 0, y: pageHeight + offset)
                    context.cgContext.scaleBy(x: 1, y: -1)
                    draw(context.cgContext)
                    context.cgContext.restoreGState()
                    offset += contentPageHeight
                }
            }
        }

        guard let pdfData, !pdfData.isEmpty else {
            pdfExportErrorMessage = "The graph could not be rendered. Please try again."
            showingPDFExportError = true
            return
        }

        pdfExportDocument = TransactionGraphPDFDocument(data: pdfData)
        pdfExportFileName = "KasSigner-Transaction-Graph-\(transaction.transactionID.prefix(12))"
        showingPDFFileExporter = true
    }
}

private struct TransactionFlowGraphView: View {
    let graph: TransactionGraphDetails
    let squareCorners: Bool
    let showsTransactionID: Bool
    let walletAddresses: Set<String>
    let showsGraphColors: Bool

    init(
        graph: TransactionGraphDetails,
        isExpanded: Binding<Bool>,
        squareCorners: Bool = false,
        showsTransactionID: Bool = true,
        walletAddresses: Set<String> = [],
        showsGraphColors: Bool = true
    ) {
        self.graph = graph
        self._isExpanded = isExpanded
        self.squareCorners = squareCorners
        self.showsTransactionID = showsTransactionID
        self.walletAddresses = Set(walletAddresses.map { $0.lowercased() })
        self.showsGraphColors = showsGraphColors
    }

    @EnvironmentObject private var preferences: AppPreferences
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .subheadline) private var graphRowHeight: CGFloat = 52
    @ScaledMetric(relativeTo: .subheadline) private var graphHeightPadding: CGFloat = 44

    @Binding var isExpanded: Bool

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)
    private let externalRecipientColor = Color.blue
    private let feeColor = Color.yellow
    private let coinbaseColor = Color.red
    private let unavailableAddressColor = Color.secondary
    private let maximumVisibleNodes = 6

    private var visibleInputs: [TransactionGraphInput] {
        isExpanded ? graph.inputs : Array(graph.inputs.prefix(maximumVisibleNodes))
    }

    private var visibleOutputs: [TransactionGraphOutput] {
        isExpanded ? graph.outputs : Array(graph.outputs.prefix(maximumVisibleNodes))
    }

    private var rightRowCount: Int {
        visibleOutputs.count + (graph.feeSompi == nil ? 0 : 1)
    }

    private var hasUnavailableAddresses: Bool {
        visibleInputs.contains { !hasUsableAddress($0.address) }
            || visibleOutputs.contains { !hasUsableAddress($0.address) }
    }

    private var graphHeight: CGFloat {
        CGFloat(max(3, visibleInputs.count, rightRowCount)) * graphRowHeight
            + graphHeightPadding
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(graph.isCoinbaseReward ? "Source" : "Inputs · \(graph.inputs.count)")
                Spacer()
                Text("Outputs · \(graph.outputs.count)")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)

            GeometryReader { proxy in
                ZStack {
                    graphLines(size: proxy.size)

                    HStack(spacing: 0) {
                        let bridgeLength = centerBridgeLength(for: proxy.size.width)
                        let curveRunway = curveRunwayLength(for: proxy.size.width)
                        let sideColumnWidth = (
                            proxy.size.width - bridgeLength - curveRunway * 2
                        ) / 2

                        inputColumn
                            .frame(width: sideColumnWidth)

                        Color.clear
                            .frame(width: curveRunway)

                        Color.clear
                            .frame(width: bridgeLength)

                        Color.clear
                            .frame(width: curveRunway)

                        outputColumn
                            .frame(width: sideColumnWidth)
                    }
                    .frame(maxHeight: .infinity)
                }
            }
            .frame(height: graphHeight)

            if showsGraphColors {
                graphLegend
            }

            if hasExpandableRows {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(expandControlTitle)
                            .font(.caption.weight(.medium))

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(SubtlePressButtonStyle())
            }

            if showsTransactionID {
                VStack(spacing: 16) {
                    Divider()

                    Button {
                        openURL(preferences.explorer.transactionURL(graph.transactionID, network: preferences.network))
                    } label: {
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Transaction ID")
                                    .font(.caption.weight(.semibold))

                                Text(graph.transactionID)
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .accessibilityHint("Opens this transaction in the selected block explorer")
                }
            }
        }
        .padding(16)
        .background {
            if squareCorners {
                Color(.secondarySystemGroupedBackground)
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var inputColumn: some View {
        VStack(spacing: 0) {
            if graph.isCoinbaseReward {
                graphLabel(title: "Coinbase", amount: nil, subtitle: "Block reward", icon: nil,
                           alignment: .trailing, semanticColor: showsGraphColors ? coinbaseColor : nil)
            }
            ForEach(visibleInputs) { input in
                graphAddressLabel(
                    address: input.address,
                    fallback: compactOutpoint(input.outpoint),
                    amount: input.amountSompi,
                    alignment: .trailing
                )
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var outputColumn: some View {
        VStack(spacing: 0) {
            ForEach(visibleOutputs) { output in
                graphAddressLabel(
                    address: output.address,
                    fallback: "Output \(output.index)",
                    amount: output.amountSompi,
                    alignment: .leading
                )
            }

            if let fee = graph.feeSompi {
                graphLabel(
                    title: "Fee",
                    amount: fee,
                    icon: "dollarsign.circle",
                    alignment: .leading,
                    semanticColor: showsGraphColors ? feeColor : nil
                )
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder
    private func graphAddressLabel(
        address: String?,
        fallback: String,
        amount: UInt64?,
        alignment: HorizontalAlignment
    ) -> some View {
        let title = address.flatMap { TransactionGraphAddress.hasPlausibleFormat($0) ? $0 : nil }
            .map { compactAddress($0, fallback: fallback) } ?? fallback
        let color = graphColor(for: address)
        if let address, TransactionGraphAddress.hasPlausibleFormat(address) {
            Button {
                openURL(preferences.explorer.addressURL(address, network: preferences.network))
            } label: {
                graphLabel(
                    title: title,
                    amount: amount,
                    icon: nil,
                    alignment: alignment,
                    semanticColor: color
                )
            }
            .buttonStyle(SubtlePressButtonStyle())
            .accessibilityLabel("Address \(address), \(amount.map(formatKas) ?? "amount unavailable")")
            .accessibilityHint("Opens this address in the selected block explorer")
        } else {
            graphLabel(
                title: title,
                amount: amount,
                icon: nil,
                alignment: alignment,
                semanticColor: color
            )
        }
    }

    private func graphLabel(
        title: String,
        amount: UInt64?,
        subtitle: String? = nil,
        icon: String?,
        alignment: HorizontalAlignment,
        semanticColor: Color?
    ) -> some View {
        HStack(spacing: 5) {
            if alignment == .leading, let icon {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(semanticColor ?? .secondary)
                    .frame(width: 14)
            }

            VStack(alignment: alignment, spacing: 2) {
                Text(title)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(semanticColor ?? Color.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                if let amount {
                    Text(formatKas(amount))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(semanticColor?.opacity(0.82) ?? Color.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .minimumScaleFactor(0.75)
                } else if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(semanticColor?.opacity(0.82) ?? Color.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment == .leading ? .leading : .trailing)

        }
        .padding(.leading, alignment == .leading ? 3 : 0)
        .padding(.trailing, alignment == .trailing ? 3 : 0)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var graphLegend: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    legendItem("Wallet Owned", color: accentColor)
                    legendItem("External Address", color: externalRecipientColor)
                    legendItem("Transaction Fee", color: feeColor)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        legendItem("Wallet Owned", color: accentColor)
                        legendItem("External Address", color: externalRecipientColor)
                        legendItem("Transaction Fee", color: feeColor)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)

                    VStack(alignment: .center, spacing: 6) {
                        HStack(spacing: 14) {
                            legendItem("Wallet Owned", color: accentColor)
                            legendItem("External Address", color: externalRecipientColor)
                        }
                        legendItem("Transaction Fee", color: feeColor)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .padding(.top, 2)
    }

    private func legendItem(_ title: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Capsule()
                .fill(color)
                .frame(width: 18, height: 2)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
    }

    private func graphColor(for address: String?) -> Color? {
        guard showsGraphColors else { return nil }
        guard let address, TransactionGraphAddress.hasPlausibleFormat(address) else {
            return unavailableAddressColor
        }
        if walletAddresses.contains(address.lowercased()) {
            return accentColor
        }
        return externalRecipientColor
    }

    private func hasUsableAddress(_ address: String?) -> Bool {
        guard let address else { return false }
        return TransactionGraphAddress.hasPlausibleFormat(address)
    }

    private func graphLines(size: CGSize) -> some View {
        Canvas { context, _ in
            let centerY = size.height / 2
            let bridgeLength = centerBridgeLength(for: size.width)
            let curveRunway = curveRunwayLength(for: size.width)
            let sideColumnWidth = (size.width - bridgeLength - curveRunway * 2) / 2
            let labelInset: CGFloat = 3
            let inputEndpointX = sideColumnWidth - labelInset
            let centerLeftX = sideColumnWidth + curveRunway
            let centerRightX = centerLeftX + bridgeLength
            let outputEndpointX = centerRightX + curveRunway + labelInset
            let lineColor = Color.secondary.opacity(0.48)
            let lineWidth: CGFloat = 1.25
            if graph.isCoinbaseReward {
                var path = Path()
                path.move(to: CGPoint(x: inputEndpointX, y: centerY))
                path.addLine(to: CGPoint(x: centerLeftX, y: centerY))
                let color = showsGraphColors ? coinbaseColor.opacity(0.78) : lineColor
                context.stroke(path, with: .color(color), lineWidth: lineWidth)
            }
            let inputCenters = rowCenters(count: visibleInputs.count, height: size.height)
            for (index, input) in visibleInputs.enumerated() {
                let y = inputCenters[index]
                var path = Path()
                path.move(to: CGPoint(x: inputEndpointX, y: y))
                path.addCurve(
                    to: CGPoint(x: centerLeftX, y: centerY),
                    control1: CGPoint(x: inputEndpointX + curveRunway * 0.72, y: y),
                    control2: CGPoint(x: centerLeftX - curveRunway * 0.72, y: centerY)
                )
                context.stroke(
                    path,
                    with: .color(graphColor(for: input.address)?.opacity(0.78) ?? lineColor),
                    lineWidth: lineWidth
                )
            }

            let outputCenters = rowCenters(count: rightRowCount, height: size.height)
            for (index, output) in visibleOutputs.enumerated() {
                let y = outputCenters[index]
                var path = Path()
                path.move(to: CGPoint(x: centerRightX, y: centerY))
                path.addCurve(
                    to: CGPoint(x: outputEndpointX, y: y),
                    control1: CGPoint(x: centerRightX + curveRunway * 0.72, y: centerY),
                    control2: CGPoint(x: outputEndpointX - curveRunway * 0.72, y: y)
                )
                context.stroke(
                    path,
                    with: .color(graphColor(for: output.address)?.opacity(0.78) ?? lineColor),
                    lineWidth: lineWidth
                )
            }

            if graph.feeSompi != nil {
                let y = outputCenters[visibleOutputs.count]
                var path = Path()
                path.move(to: CGPoint(x: centerRightX, y: centerY))
                path.addCurve(
                    to: CGPoint(x: outputEndpointX, y: y),
                    control1: CGPoint(x: centerRightX + curveRunway * 0.72, y: centerY),
                    control2: CGPoint(x: outputEndpointX - curveRunway * 0.72, y: y)
                )
                let color = showsGraphColors ? feeColor : lineColor
                context.stroke(path, with: .color(color.opacity(0.82)), lineWidth: lineWidth)
            }

            var centerLine = Path()
            centerLine.move(to: CGPoint(x: centerLeftX, y: centerY))
            centerLine.addLine(to: CGPoint(x: centerRightX, y: centerY))
            context.stroke(centerLine, with: .color(lineColor), lineWidth: lineWidth)
        }
        .allowsHitTesting(false)
    }

    private func centerBridgeLength(for width: CGFloat) -> CGFloat {
        min(max(width * 0.055, 20), 30)
    }

    private func curveRunwayLength(for width: CGFloat) -> CGFloat {
        min(max(width * 0.085, 26), 34)
    }

    private func rowCenters(count: Int, height: CGFloat) -> [CGFloat] {
        guard count > 0 else { return [] }
        let rowHeight = height / CGFloat(count)
        return (0..<count).map { rowHeight * (CGFloat($0) + 0.5) }
    }

    private func compactAddress(_ address: String?, fallback: String) -> String {
        guard let address, !address.isEmpty else { return fallback }
        let displayAddress = address.lowercased().hasPrefix("kaspa:")
            ? String(address.dropFirst("kaspa:".count))
            : address
        let visibleCharacters = dynamicTypeSize.isAccessibilitySize ? 4 : 6
        guard displayAddress.count > visibleCharacters * 2 else { return displayAddress }
        return String(displayAddress.prefix(visibleCharacters))
            + "..."
            + String(displayAddress.suffix(visibleCharacters))
    }

    private func compactOutpoint(_ outpoint: String) -> String {
        guard let separator = outpoint.lastIndex(of: ":") else {
            return String(outpoint.prefix(10))
        }
        return String(outpoint.prefix(8)) + "…" + outpoint[separator...]
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + preferences.network.currencySymbol
    }

    private var hasExpandableRows: Bool {
        graph.inputs.count > maximumVisibleNodes || graph.outputs.count > maximumVisibleNodes
    }

    private var expandControlTitle: String {
        guard isExpanded else {
            let hiddenInputs = graph.inputs.count - visibleInputs.count
            let hiddenOutputs = graph.outputs.count - visibleOutputs.count
            if hiddenInputs > 0 && hiddenOutputs > 0 {
                return "Show \(hiddenInputs) more inputs and \(hiddenOutputs) more outputs"
            }
            if hiddenInputs > 0 { return "Show \(hiddenInputs) more inputs" }
            return "Show \(hiddenOutputs) more outputs"
        }

        return "Show fewer"
    }
}
