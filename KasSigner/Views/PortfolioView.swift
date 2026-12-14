import Charts
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct PortfolioView: View {
    private enum TimeRange: String, CaseIterable, Identifiable {
        case day = "24H"
        case week = "7D"
        case month = "30D"
        case quarter = "90D"
        case all = "All"

        var id: Self { self }

        var days: String? {
            switch self {
            case .day: "1"
            case .week: "7"
            case .month: "30"
            case .quarter: "90"
            case .all: nil
            }
        }
    }

    private enum PortfolioSection: String, CaseIterable, Identifiable {
        case holdings = "Overview"
        case transactions = "Transactions"

        var id: Self { self }
    }

    private enum AccountEditorPresentation: Identifiable {
        case create
        case edit(PortfolioAccount)

        var id: String {
            switch self {
            case .create: "create"
            case .edit(let account): account.id.uuidString
            }
        }

        var account: PortfolioAccount? {
            switch self {
            case .create: nil
            case .edit(let account): account
            }
        }
    }

    private struct CSVImportAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    private struct RenderSnapshot {
        let transactions: [PortfolioTransaction]
        let summary: PortfolioHoldingSummary
    }

    private struct ChartRequestID: Hashable {
        let range: TimeRange
        let portfolioID: String
        let historyRevision: Int
        let transactionRevision: Int
    }

    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var priceService: PriceService
    @Query(sort: \PortfolioAccount.createdAt) private var accounts: [PortfolioAccount]
    @Query(sort: \PortfolioTransaction.timestamp, order: .reverse)
    private var transactions: [PortfolioTransaction]

    @AppStorage("kassigner.portfolio.selectedID.v1")
    private var selectedPortfolioID = ""
    @State private var selectedSection: PortfolioSection = .holdings
    @State private var selectedRange: TimeRange = .day
    @State private var accountPendingDeletion: PortfolioAccount?
    @State private var accountEditorPresentation: AccountEditorPresentation?
    @State private var showingTransactionEditor = false
    @State private var transactionEditorDetent: PresentationDetent = .fraction(0.9)
    @State private var selectedTransaction: PortfolioTransaction?
    @State private var transactionBeingEdited: PortfolioTransaction?
    @State private var openEditorAfterDetailDismisses = false
    @State private var chartCoverageComplete = false
    @State private var chartCoverageMessage: String?
    @State private var loadedChartPrices: [HistoricalPricePoint] = []
    @State private var loadedChartRequestID: ChartRequestID?
    @State private var chartPoints: [PortfolioChartPoint] = []
    @State private var selectionChartPoints: [PortfolioChartPoint] = []
    @State private var chartValueDomain: ClosedRange<Double> = 0...1
    @State private var isLoadingChart = false
    @State private var chartLoadFailed = false
    @State private var selectedChartPoint: PortfolioChartPoint?
    @State private var isSummaryExpanded = false
    @State private var showingCSVFileImporter = false
    @State private var csvImportPreview: PortfolioCSVImportPreview?
    @State private var csvImportAlert: CSVImportAlert?
    @State private var showingCSVFileExporter = false
    @State private var csvExportDocument: PortfolioCSVDocument?
    @State private var csvExportFileName = "KasSigner-Portfolio-Transactions"

    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        let snapshot = renderSnapshot

        NavigationStack {
            Group {
                if accounts.isEmpty {
                    emptyState
                } else {
                    portfolioContent(snapshot: snapshot)
                }
            }
            .navigationTitle(accounts.isEmpty ? "Portfolio" : "")
            .navigationBarTitleDisplayMode(accounts.isEmpty ? .large : .inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        beginAddingAccount()
                    } label: {
                        Image(systemName: "plus")
                    }
                    .tint(activePortfolioColor)
                    .accessibilityLabel("Add Portfolio Account")
                }

                if let selectedAccount {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button {
                                beginEditing(selectedAccount)
                            } label: {
                                Label("Edit Account", systemImage: "pencil")
                            }

                            Button {
                                showingCSVFileImporter = true
                            } label: {
                                Label("Import CSV", systemImage: "square.and.arrow.down")
                            }

                            Button {
                                beginCSVExport(for: selectedAccount)
                            } label: {
                                Label("Export CSV", systemImage: "square.and.arrow.up")
                            }
                            .disabled(transactionsForSelectedAccount.isEmpty)

                            Button(role: .destructive) {
                                accountPendingDeletion = selectedAccount
                            } label: {
                                Label("Delete Account", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .tint(activePortfolioColor)
                        .accessibilityLabel("Portfolio Account Actions")
                    }
                }
            }
        }
        .sheet(item: $accountEditorPresentation) { presentation in
            PortfolioAccountEditor(account: presentation.account) { draft in
                saveAccount(draft, editing: presentation.account)
            }
        }
        .sheet(isPresented: $showingTransactionEditor) {
            PortfolioTransactionEditor(
                accounts: accounts,
                initialPortfolioID: transactionBeingEdited?.portfolioID ?? selectedPortfolioUUID,
                transaction: transactionBeingEdited,
                availableHoldingsByPortfolio: availableHoldingsByPortfolio,
                accentColor: activePortfolioColor
            ) { draft in
                saveTransaction(draft)
            }
            .id(transactionBeingEdited?.id.uuidString ?? "new-transaction")
            .presentationDetents([.fraction(0.9)], selection: $transactionEditorDetent)
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $selectedTransaction, onDismiss: {
            if openEditorAfterDetailDismisses {
                openEditorAfterDetailDismisses = false
                transactionEditorDetent = .fraction(0.9)
                showingTransactionEditor = true
            }
        }) { transaction in
            PortfolioTransactionDetail(
                transaction: transaction,
                portfolioName: accountName(for: transaction.portfolioID) ?? "Unknown Portfolio",
                accentColor: activePortfolioColor,
                onEdit: {
                    transactionBeingEdited = transaction
                    openEditorAfterDetailDismisses = true
                    selectedTransaction = nil
                },
                onDelete: {
                    deleteTransaction(transaction)
                    selectedTransaction = nil
                }
            )
            .presentationDetents([.fraction(0.9)])
            .presentationDragIndicator(.visible)
        }
        .fileImporter(
            isPresented: $showingCSVFileImporter,
            allowedContentTypes: [.commaSeparatedText, .plainText]
        ) { result in
            handleCSVSelection(result)
        }
        .fileExporter(
            isPresented: $showingCSVFileExporter,
            document: csvExportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: csvExportFileName
        ) { result in
            handleCSVExport(result)
        }
        .sheet(item: $csvImportPreview) { preview in
            PortfolioCSVImportPreviewView(
                preview: preview,
                portfolioName: accountName(for: preview.portfolioID) ?? "Unknown Portfolio",
                accentColor: activePortfolioColor,
                onCancel: { csvImportPreview = nil },
                onImport: { importCSVTransactions(preview) }
            )
            .presentationDetents([.fraction(0.9)])
            .presentationDragIndicator(.visible)
        }
        .alert(item: $csvImportAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
        .confirmationDialog(
            "Delete Portfolio Account?",
            isPresented: Binding(
                get: { accountPendingDeletion != nil },
                set: { if !$0 { accountPendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: accountPendingDeletion
        ) { account in
            Button("Delete Portfolio Account", role: .destructive) {
                deleteAccount(account)
            }
            Button("Cancel", role: .cancel) {}
        } message: { account in
            Text("“\(account.name)” and its future portfolio transactions will be removed from this device.")
        }
        .onChange(of: accounts.map(\.id)) { _, accountIDs in
            guard !accountIDs.isEmpty else {
                selectedPortfolioID = ""
                return
            }
            guard !selectedPortfolioID.isEmpty else { return }
            guard let selectedPortfolioUUID,
                  accountIDs.contains(selectedPortfolioUUID) else {
                selectedPortfolioID = accountIDs[0].uuidString
                return
            }
        }
        .task {
            await priceService.refresh(preferences: preferences)
        }
        .task(id: chartRequestID(for: snapshot.transactions)) {
            await loadChartHistory(transactions: snapshot.transactions)
        }
        .onChange(of: priceService.lastUpdated) { _, _ in
            guard loadedChartRequestID == chartRequestID(for: snapshot.transactions) else { return }
            updatePortfolioChart(transactions: snapshot.transactions)
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Portfolio", systemImage: "briefcase.fill")
        } description: {
            Text("Create an account to start tracking \(preferences.network.currencySymbol) buys, sells, and transfers.")
        } actions: {
            Button("New Portfolio") {
                beginAddingAccount()
            }
            .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func portfolioContent(snapshot: RenderSnapshot) -> some View {
        if selectedSection == .holdings {
            ScrollView {
                VStack(spacing: 16) {
                    largePortfolioMenu
                    valueCard(summary: snapshot.summary)
                    chartCard(transactions: snapshot.transactions)
                    holdingsSection(summary: snapshot.summary)
                }
                .padding()
            }
        } else {
            VStack(spacing: 0) {
                VStack(spacing: 16) {
                    largePortfolioMenu
                    valueCard(summary: snapshot.summary)
                }
                .padding(.horizontal)
                .padding(.top)

                ScrollView {
                    transactionsSection(displayedTransactions: snapshot.transactions)
                        .padding(.horizontal)
                        .padding(.top, 16)
                        .padding(.bottom)
                }
            }
        }
    }

    private var largePortfolioMenu: some View {
        Menu {
            Button {
                selectedPortfolioID = ""
            } label: {
                if selectedPortfolioID.isEmpty {
                    Label("All Portfolios", systemImage: "checkmark")
                } else {
                    Text("All Portfolios")
                }
            }

            Divider()

            ForEach(accounts) { account in
                Button {
                    selectedPortfolioID = account.id.uuidString
                } label: {
                    if selectedPortfolioID == account.id.uuidString {
                        Label(account.name, systemImage: "checkmark")
                    } else {
                        Text(account.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 7) {
                Text(selectedAccount?.name ?? "All Portfolios")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)

                Image(systemName: "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(activePortfolioColor)

                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Select Portfolio")
        .accessibilityValue(selectedAccount?.name ?? "All Portfolios")
    }

    private func valueCard(summary: PortfolioHoldingSummary) -> some View {
        VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Portfolio Value")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(portfolioChangePeriodText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                PortfolioValueRow(
                    valueText: displayedPortfolioValueText(summary: summary),
                    changeText: portfolioChangeText,
                    changeColor: portfolioChangeColor
                )
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(uiColor: .secondarySystemBackground),
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )

            sectionSelector
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sectionSelector: some View {
        HStack(spacing: 0) {
            ForEach(PortfolioSection.allCases) { section in
                sectionButton(section)
            }
        }
        .padding(.top, 2)
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func sectionButton(_ section: PortfolioSection) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                selectedSection = section
            }
        } label: {
            VStack(spacing: 9) {
                Text(section.rawValue)
                    .font(.subheadline.weight(selectedSection == section ? .semibold : .regular))
                    .foregroundStyle(selectedSection == section ? .primary : .secondary)

                Capsule()
                    .fill(selectedSection == section ? activePortfolioColor : .clear)
                    .frame(height: 3)
                    .padding(.horizontal, 18)
            }
            .padding(.top, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityAddTraits(selectedSection == section ? .isSelected : [])
    }

    private func chartCard(
        transactions: [PortfolioTransaction]
    ) -> some View {
        VStack(spacing: 16) {
            HStack(spacing: 4) {
                ForEach(TimeRange.allCases) { range in
                    Button {
                        selectedRange = range
                        selectedChartPoint = nil
                    } label: {
                        Text(range.rawValue)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                selectedRange == range ? activePortfolioColor.opacity(0.18) : .clear,
                                in: Capsule()
                            )
                            .foregroundStyle(selectedRange == range ? activePortfolioColor : .secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            Group {
                if isLoadingChart && chartPoints.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 230)
                } else if chartLoadFailed && chartPoints.isEmpty {
                    ContentUnavailableView {
                        Label("Chart Unavailable", systemImage: "wifi.exclamationmark")
                    } actions: {
                        Button("Try Again") {
                            Task { await loadChartHistory(transactions: transactions) }
                        }
                    }
                    .frame(minHeight: 230)
                } else if chartPoints.isEmpty {
                    ContentUnavailableView("No Chart Data", systemImage: "chart.xyaxis.line")
                        .frame(minHeight: 230)
                } else {
                    portfolioChart
                }
            }
            if let chartCoverageMessage {
                Text(chartCoverageMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ChartFreshnessNote(priceService: priceService)
        }
        .padding()
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private var portfolioChart: some View {
        Chart {
            ForEach(chartPoints) { point in
                AreaMark(
                    x: .value("Time", point.timestamp),
                    yStart: .value("Baseline", chartValueDomain.lowerBound),
                    yEnd: .value("Portfolio Value", point.valueUSD)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [activePortfolioColor.opacity(0.28), activePortfolioColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("Time", point.timestamp),
                    y: .value("Portfolio Value", point.valueUSD)
                )
                .foregroundStyle(activePortfolioColor)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }

            if let selectedChartPoint {
                RuleMark(x: .value("Selected Time", selectedChartPoint.timestamp))
                    .foregroundStyle(activePortfolioColor)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                PointMark(
                    x: .value("Selected Time", selectedChartPoint.timestamp),
                    y: .value("Selected Value", selectedChartPoint.valueUSD)
                )
                .foregroundStyle(activePortfolioColor)
                .symbolSize(55)

            }
        }
        .chartYScale(domain: chartValueDomain)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    .foregroundStyle(.secondary.opacity(0.25))
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(chartAxisDate(date))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
                    .foregroundStyle(.secondary.opacity(0.25))
                AxisValueLabel {
                    if let amount = value.as(Double.self) {
                        Text(compactCurrency(amount))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                ZStack(alignment: .topLeading) {
                    Rectangle()
                        .fill(.clear)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { gesture in
                                    guard let plotFrameAnchor = proxy.plotFrame else { return }
                                    let plotFrame = geometry[plotFrameAnchor]
                                    let xPosition = gesture.location.x - plotFrame.origin.x
                                    guard xPosition >= 0,
                                          xPosition <= plotFrame.width,
                                          let date: Date = proxy.value(atX: xPosition) else {
                                        return
                                    }
                                    let nearestPoint = nearestChartPoint(to: date)
                                    if nearestPoint != selectedChartPoint {
                                        selectedChartPoint = nearestPoint
                                    }
                                }
                                .onEnded { _ in
                                    selectedChartPoint = nil
                                }
                        )

                    if let selectedChartPoint, let plotFrameAnchor = proxy.plotFrame,
                       let x = proxy.position(forX: selectedChartPoint.timestamp),
                       let y = proxy.position(forY: selectedChartPoint.valueUSD) {
                        let plotFrame = geometry[plotFrameAnchor]
                        ChartSelectionBubbleLayout(anchor: CGPoint(x: plotFrame.minX + x, y: plotFrame.minY + y)) {
                            Text(chartSelectionTime(selectedChartPoint.timestamp))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                                .overlay {
                                    Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                                }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .allowsHitTesting(false)
                    }
                }
            }
        }
        .frame(height: 250)
        .accessibilityLabel("Portfolio value chart")
    }

    private func holdingsSection(summary: PortfolioHoldingSummary) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            NavigationLink {
                KaspaPriceDetail(
                    priceService: priceService,
                    preferences: preferences,
                    accentColor: activePortfolioColor
                )
            } label: {
                HStack(spacing: 12) {
                    Image("KaspaLogo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Kaspa")
                            .font(.subheadline.weight(.semibold))
                        Text(preferences.network.currencySymbol)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(holdingAmountText(summary: summary))
                            .font(.subheadline.weight(.semibold))
                        Text(holdingValueText(summary: summary))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)

            Divider()
            newTransactionButton
            holdingSummaryCard(summary: summary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
        .padding(.vertical, 6)
    }

    private func holdingSummaryCard(summary: PortfolioHoldingSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            DisclosureGroup(isExpanded: $isSummaryExpanded) {
                VStack(alignment: .leading, spacing: 0) {
                    Divider().padding(.vertical, 11)
                    summaryRow("KAS Price", value: kasPriceText)
                    Divider().padding(.vertical, 11)
                    summaryRow(
                        "Unrealized P/L",
                        value: unrealizedProfitLossText(summary: summary),
                        valueColor: unrealizedProfitLossColor(summary: summary)
                    )
                    Divider().padding(.vertical, 11)
                    summaryRow("Average Buy Price", value: averageCostText(summary: summary))
                    Divider().padding(.vertical, 11)
                    summaryRow("Cost Basis", value: currency(summary.costBasis))
                    Divider().padding(.vertical, 11)
                    summaryRow("Bought", value: kasAmount(summary.totalBought))
                    Divider().padding(.vertical, 11)
                    summaryRow("Sold", value: kasAmount(summary.totalSold))
                    Divider().padding(.vertical, 11)
                    summaryRow("Transferred In", value: kasAmount(summary.totalTransferredIn))
                    Divider().padding(.vertical, 11)
                    summaryRow("Transferred Out", value: kasAmount(summary.totalTransferredOut))
                }
            } label: {
                Text("Summary")
                    .font(.headline)
                    .foregroundStyle(.primary)
            }
            .tint(.primary)
        }
        .padding()
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private func summaryRow(
        _ title: String,
        value: String,
        valueColor: Color = .primary
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }

    private func transactionsSection(
        displayedTransactions: [PortfolioTransaction]
    ) -> some View {
        let lastTransactionID = displayedTransactions.last?.id

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Transactions")
                    .font(.headline)

                Spacer()

                Button(action: presentNewTransactionEditor) {
                    Image(systemName: "plus")
                        .font(.headline)
                }
                .tint(activePortfolioColor)
                .accessibilityLabel("New Portfolio Transaction")
            }

            if displayedTransactions.isEmpty {
                HStack(spacing: 12) {
                    themedIcon("arrow.left.arrow.right")
                    Text("No Transactions")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 24)
            } else {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(displayedTransactions) { transaction in
                        transactionRow(transaction)
                        if transaction.id != lastTransactionID {
                            Divider()
                        }
                    }
                }
            }

            newTransactionButton
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 2)
        .padding(.top, 4)
    }

    private var newTransactionButton: some View {
        Button(action: presentNewTransactionEditor) {
            Label("New Transaction", systemImage: "plus")
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
        }
        .buttonStyle(.borderedProminent)
        .tint(activePortfolioColor)
        .accessibilityLabel("New Portfolio Transaction")
    }

    private func presentNewTransactionEditor() {
        transactionBeingEdited = nil
        transactionEditorDetent = .fraction(0.9)
        showingTransactionEditor = true
    }

    private func transactionRow(_ transaction: PortfolioTransaction) -> some View {
        Button {
            selectedTransaction = transaction
        } label: {
            HStack(spacing: 12) {
                themedIcon(transactionIcon(for: transaction.type))

                VStack(alignment: .leading, spacing: 3) {
                    Text(transaction.type)
                        .font(.subheadline.weight(.semibold))
                    HStack(spacing: 5) {
                        if selectedAccount == nil,
                           let accountName = accountName(for: transaction.portfolioID) {
                            Text(accountName)
                            Text("•")
                        }
                        Text(transaction.timestamp.formatted(date: .abbreviated, time: .shortened))
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                VStack(alignment: .trailing, spacing: 3) {
                    Text(transaction.kasAmount.formatted(.number.grouping(.automatic)) + " \(preferences.network.currencySymbol)")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text((transaction.kasAmount * transaction.kasPriceUSD).formatted(
                        .currency(code: "USD").precision(.fractionLength(2))
                    ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private func themedIcon(_ systemImage: String) -> some View {
        Image(systemName: systemImage)
            .font(.title2)
            .foregroundStyle(activePortfolioColor)
            .frame(width: 38, height: 38)
            .background(activePortfolioColor.opacity(0.12), in: Circle())
    }

    private var selectedAccount: PortfolioAccount? {
        guard let selectedPortfolioUUID else { return nil }
        return accounts.first(where: { $0.id == selectedPortfolioUUID })
    }

    private var selectedPortfolioUUID: UUID? {
        UUID(uuidString: selectedPortfolioID)
    }

    private var renderSnapshot: RenderSnapshot {
        let visibleTransactions: [PortfolioTransaction]
        if let selectedPortfolioUUID {
            visibleTransactions = transactions.filter {
                $0.portfolioID == selectedPortfolioUUID
            }
        } else {
            visibleTransactions = transactions
        }
        return RenderSnapshot(
            transactions: visibleTransactions,
            summary: PortfolioHoldingSummary(transactions: visibleTransactions)
        )
    }

    private var availableHoldingsByPortfolio: [UUID: Double] {
        Dictionary(uniqueKeysWithValues: accounts.map { account in
            let applicableTransactions = transactions.filter {
                $0.portfolioID == account.id && $0.id != transactionBeingEdited?.id
            }
            return (
                account.id,
                PortfolioHoldingSummary(transactions: applicableTransactions).holdings
            )
        })
    }

    private func holdingAmountText(summary: PortfolioHoldingSummary) -> String {
        summary.holdings.formatted(
            .number.grouping(.automatic).precision(.fractionLength(0...8))
        ) + " \(preferences.network.currencySymbol)"
    }

    private func holdingValueText(summary: PortfolioHoldingSummary) -> String {
        guard let kasPriceUSD = priceService.price(for: .usd) else { return "—" }
        return (summary.holdings * kasPriceUSD).formatted(.currency(code: "USD"))
    }

    private var kasPriceText: String {
        guard let kasPriceUSD = priceService.price(for: .usd) else { return "—" }
        return kasPriceUSD.formatted(
            .currency(code: "USD").precision(.fractionLength(4))
        )
    }

    private func averageCostText(summary: PortfolioHoldingSummary) -> String {
        guard let averageCost = summary.averageCost else { return "—" }
        return averageCost.formatted(
            .currency(code: "USD").precision(.fractionLength(0...8))
        )
    }

    private func unrealizedProfitLoss(summary: PortfolioHoldingSummary) -> Double? {
        guard let kasPriceUSD = priceService.price(for: .usd) else { return nil }
        return (summary.holdings * kasPriceUSD) - summary.remainingCostBasis
    }

    private func unrealizedProfitLossText(summary: PortfolioHoldingSummary) -> String {
        guard let unrealizedProfitLoss = unrealizedProfitLoss(summary: summary) else { return "—" }
        return currency(unrealizedProfitLoss)
    }

    private func unrealizedProfitLossColor(summary: PortfolioHoldingSummary) -> Color {
        guard let unrealizedProfitLoss = unrealizedProfitLoss(summary: summary) else { return .secondary }
        if unrealizedProfitLoss > 0 { return .green }
        if unrealizedProfitLoss < 0 { return .red }
        return .secondary
    }

    private func kasAmount(_ value: Double) -> String {
        value.formatted(
            .number.grouping(.automatic).precision(.fractionLength(0...8))
        ) + " \(preferences.network.currencySymbol)"
    }

    private func currency(_ value: Double) -> String {
        value.formatted(.currency(code: "USD"))
    }

    private func displayedPortfolioValueText(summary: PortfolioHoldingSummary) -> String {
        guard let selectedChartPoint else { return holdingValueText(summary: summary) }
        return selectedChartPoint.valueUSD.formatted(.currency(code: "USD"))
    }

    private var portfolioChange: Double? {
        guard chartCoverageComplete,
              let firstValue = selectionChartPoints.first?.valueUSD,
              let lastValue = selectionChartPoints.last?.valueUSD,
              firstValue.isFinite,
              lastValue.isFinite,
              firstValue > 0 else {
            return nil
        }

        let change = ((lastValue - firstValue) / firstValue) * 100
        return change.isFinite ? change : nil
    }

    private var portfolioChangeText: String {
        guard let portfolioChange else { return "—" }
        return portfolioChange.formatted(
            .number
                .sign(strategy: .always())
                .precision(.fractionLength(2))
        ) + "%"
    }

    private var portfolioChangeColor: Color {
        guard let portfolioChange else { return .secondary }
        if portfolioChange > 0 { return .green }
        if portfolioChange < 0 { return .red }
        return .secondary
    }

    private var portfolioChangePeriodText: String {
        selectedRange == .all ? "All-Time Change" : "\(selectedRange.rawValue) Change"
    }

    private func chartYDomain(for points: [PortfolioChartPoint]) -> ClosedRange<Double> {
        PortfolioChartBuilder.valueDomain(for: points)
    }

    private func chartRequestID(
        for visibleTransactions: [PortfolioTransaction]
    ) -> ChartRequestID {
        var hasher = Hasher()
        for transaction in visibleTransactions {
            hasher.combine(transaction.id)
            hasher.combine(transaction.timestamp)
            hasher.combine(transaction.type)
            hasher.combine(transaction.kasAmount)
        }
        return ChartRequestID(
            range: selectedRange,
            portfolioID: selectedPortfolioID,
            historyRevision: priceService.historyRevision,
            transactionRevision: hasher.finalize()
        )
    }

    private func loadChartHistory(
        transactions visibleTransactions: [PortfolioTransaction]
    ) async {
        isLoadingChart = true
        loadedChartRequestID = nil
        chartCoverageComplete = false
        chartCoverageMessage = nil
        chartLoadFailed = false
        selectedChartPoint = nil

        do {
            let days = selectedRange.days ?? allHistoryDays(for: visibleTransactions)
            let prices = try await priceService.cachedHistoricalUSDPrices(days: days, includeCurrentPrice: false, includeBoundaryPoint: true)
            guard !Task.isCancelled else { return }
            let applicableTransactions = visibleTransactions.sorted(
                by: PortfolioTransactionOrder.ascending
            )
            guard applicableTransactions.first?.timestamp != nil else {
                chartPoints = []
                selectionChartPoints = []
                chartValueDomain = 0...1
                chartLoadFailed = false
                isLoadingChart = false
                return
            }

            loadedChartPrices = prices
            loadedChartRequestID = chartRequestID(for: visibleTransactions)
            updatePortfolioChart(transactions: applicableTransactions)
            chartLoadFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            chartPoints = []
            selectionChartPoints = []
            chartValueDomain = 0...1
            chartLoadFailed = true
        }
        isLoadingChart = false
    }

    private func updatePortfolioChart(transactions: [PortfolioTransaction]) {
        let previousEndpoint = selectionChartPoints.last
        let prices = ChartLivePriceSeries.points(
            history: loadedChartPrices, quote: priceService.price(for: .usd), quoteTimestamp: priceService.lastUpdated
        )
        let now = Date()
        let firstTransaction = transactions.map(\.timestamp).min()
        let rangeStart = selectedRange.days.flatMap(Double.init).map { now.addingTimeInterval(-$0 * 86_400) }
        let start = [rangeStart, firstTransaction].compactMap { $0 }.max()
        let window = ChartHistoryWindow.prepare(
            prices: prices, start: start, now: now,
            maximumGap: selectedRange == .day ? 2 * 60 * 60 : 36 * 60 * 60
        )
        chartCoverageComplete = window.isComplete
        chartCoverageMessage = transactions.isEmpty || window.isComplete ? nil
            : "Price history is incomplete for this period. Change unavailable."
        let fullResolutionPoints = PortfolioChartBuilder.points(transactions: transactions, prices: window.points)
        selectionChartPoints = fullResolutionPoints
        chartPoints = PortfolioChartBuilder.downsampled(fullResolutionPoints, maximumCount: 90)
        chartValueDomain = chartYDomain(for: fullResolutionPoints)
        if let selectedChartPoint {
            self.selectedChartPoint = selectedChartPoint == previousEndpoint
                ? fullResolutionPoints.last
                : PortfolioChartBuilder.selectedPoint(at: selectedChartPoint.timestamp, in: chartPoints)
        }
    }

    private func allHistoryDays(
        for visibleTransactions: [PortfolioTransaction]
    ) -> String {
        guard let earliest = visibleTransactions.map(\.timestamp).min() else { return "1" }
        let elapsedDays = Calendar.current.dateComponents([.day], from: earliest, to: Date()).day ?? 1
        return String(max(1, elapsedDays + 1))
    }

    private func nearestChartPoint(to date: Date) -> PortfolioChartPoint? {
        PortfolioChartBuilder.selectedPoint(at: date, in: chartPoints)
    }

    private func chartSelectionTime(_ date: Date) -> String {
        switch selectedRange {
        case .day:
            date.formatted(date: .omitted, time: .shortened)
        default:
            date.formatted(date: .abbreviated, time: .shortened)
        }
    }

    private func chartAxisDate(_ date: Date) -> String {
        switch selectedRange {
        case .day:
            date.formatted(.dateTime.hour().minute())
        case .week, .month:
            date.formatted(.dateTime.month(.abbreviated).day())
        case .quarter, .all:
            date.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
        }
    }

    private func compactCurrency(_ value: Double) -> String {
        let magnitude = abs(value)
        if magnitude >= 1_000_000_000 {
            return "$" + (value / 1_000_000_000).formatted(.number.precision(.fractionLength(0...1))) + "B"
        }
        if magnitude >= 1_000_000 {
            return "$" + (value / 1_000_000).formatted(.number.precision(.fractionLength(0...1))) + "M"
        }
        if magnitude >= 1_000 {
            return "$" + (value / 1_000).formatted(.number.precision(.fractionLength(0...1))) + "K"
        }
        return value.formatted(.currency(code: "USD").precision(.fractionLength(0...2)))
    }

    private var activePortfolioColor: Color {
        selectedAccount.map(accountColor) ?? teal
    }

    private func beginAddingAccount() {
        accountEditorPresentation = .create
    }

    private func beginEditing(_ account: PortfolioAccount) {
        accountEditorPresentation = .edit(account)
    }

    private func saveAccount(_ draft: PortfolioAccountDraft, editing account: PortfolioAccount?) {
        if let account {
            account.name = draft.name
            account.accentName = draft.accentName
        } else {
            let account = PortfolioAccount(
                name: draft.name,
                accentName: draft.accentName
            )
            modelContext.insert(account)
            selectedPortfolioID = account.id.uuidString
        }

        try? modelContext.save()
    }

    private func saveTransaction(_ draft: PortfolioTransactionDraft) {
        if let transactionBeingEdited {
            transactionBeingEdited.portfolioID = draft.portfolioID
            transactionBeingEdited.type = draft.type.rawValue
            transactionBeingEdited.kasAmount = draft.kasAmount
            transactionBeingEdited.kasPriceUSD = draft.kasPriceUSD
            transactionBeingEdited.feeUSD = draft.feeUSD
            transactionBeingEdited.timestamp = draft.timestamp
            transactionBeingEdited.notes = draft.notes
        } else {
            modelContext.insert(PortfolioTransaction(
                portfolioID: draft.portfolioID,
                type: draft.type.rawValue,
                kasAmount: draft.kasAmount,
                kasPriceUSD: draft.kasPriceUSD,
                timestamp: draft.timestamp,
                notes: draft.notes,
                feeUSD: draft.feeUSD
            ))
        }
        try? modelContext.save()
        transactionBeingEdited = nil
    }

    private func handleCSVSelection(_ result: Result<URL, Error>) {
        guard let account = selectedAccount else {
            csvImportAlert = CSVImportAlert(
                title: "Select a Portfolio",
                message: "Choose one portfolio before importing transactions."
            )
            return
        }

        switch result {
        case .success(let url):
            let hasAccess = url.startAccessingSecurityScopedResource()
            defer {
                if hasAccess { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                csvImportPreview = try PortfolioCSVImporter.preview(
                    data: data,
                    fileName: url.lastPathComponent,
                    portfolioID: account.id,
                    existingTransactions: transactions
                )
            } catch {
                csvImportAlert = CSVImportAlert(
                    title: "Unable to Import CSV",
                    message: error.localizedDescription
                )
            }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                csvImportAlert = CSVImportAlert(
                    title: "Unable to Open CSV",
                    message: error.localizedDescription
                )
            }
        }
    }

    private var transactionsForSelectedAccount: [PortfolioTransaction] {
        guard let selectedPortfolioUUID else { return [] }
        return transactions.filter { $0.portfolioID == selectedPortfolioUUID }
    }

    private func beginCSVExport(for account: PortfolioAccount) {
        let portfolioTransactions = transactions.filter { $0.portfolioID == account.id }
        guard !portfolioTransactions.isEmpty else {
            csvImportAlert = CSVImportAlert(
                title: "Nothing to Export",
                message: "Add a transaction to this portfolio before exporting a CSV."
            )
            return
        }

        csvExportDocument = PortfolioCSVExporter.document(transactions: portfolioTransactions)
        csvExportFileName = PortfolioCSVExporter.suggestedFileName(portfolioName: account.name)
        showingCSVFileExporter = true
    }

    private func handleCSVExport(_ result: Result<URL, Error>) {
        defer { csvExportDocument = nil }
        switch result {
        case .success(let url):
            csvImportAlert = CSVImportAlert(
                title: "Export Complete",
                message: "Saved \(url.lastPathComponent) to Files."
            )
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                csvImportAlert = CSVImportAlert(
                    title: "Unable to Export CSV",
                    message: error.localizedDescription
                )
            }
        }
    }

    private func importCSVTransactions(_ preview: PortfolioCSVImportPreview) {
        guard accounts.contains(where: { $0.id == preview.portfolioID }) else {
            csvImportPreview = nil
            csvImportAlert = CSVImportAlert(
                title: "Portfolio Unavailable",
                message: "The selected portfolio no longer exists."
            )
            return
        }

        let createdAt = Date()
        for (index, transaction) in preview.transactions.enumerated() {
            modelContext.insert(PortfolioTransaction(
                portfolioID: preview.portfolioID,
                type: transaction.type.rawValue,
                kasAmount: transaction.kasAmount,
                kasPriceUSD: transaction.kasPriceUSD,
                timestamp: transaction.timestamp,
                notes: transaction.notes,
                createdAt: createdAt.addingTimeInterval(Double(index) / 1_000),
                feeUSD: transaction.feeUSD
            ))
        }

        do {
            try modelContext.save()
            csvImportPreview = nil
            csvImportAlert = CSVImportAlert(
                title: "Import Complete",
                message: "Imported \(preview.transactions.count) transactions."
            )
        } catch {
            modelContext.rollback()
            csvImportPreview = nil
            csvImportAlert = CSVImportAlert(
                title: "Import Failed",
                message: "No transactions were imported."
            )
        }
    }

    private func deleteTransaction(_ transaction: PortfolioTransaction) {
        modelContext.delete(transaction)
        try? modelContext.save()
    }

    private func deleteAccount(_ account: PortfolioAccount) {
        if selectedPortfolioID == account.id.uuidString {
            selectedPortfolioID = accounts
                .first(where: { $0.id != account.id })?
                .id.uuidString ?? ""
        }
        for transaction in transactions where transaction.portfolioID == account.id {
            modelContext.delete(transaction)
        }
        modelContext.delete(account)
        try? modelContext.save()
        accountPendingDeletion = nil
    }

    private func accountName(for id: UUID) -> String? {
        accounts.first(where: { $0.id == id })?.name
    }

    private func transactionIcon(for type: String) -> String {
        switch type {
        case PortfolioTransactionType.buy.rawValue: "plus.circle"
        case PortfolioTransactionType.sell.rawValue: "minus.circle"
        case PortfolioTransactionType.transferIn.rawValue: "arrow.down.circle"
        case PortfolioTransactionType.transferOut.rawValue: "arrow.up.circle"
        default: "arrow.left.arrow.right.circle"
        }
    }

    private func accountColor(_ account: PortfolioAccount) -> Color {
        switch account.accentName {
        case "blue": .blue
        case "indigo": .indigo
        case "orange": .orange
        case "red", "purple": .red
        default: teal
        }
    }
}

struct KaspaPriceDetail: View {
    private enum ConverterPriceMode: String, CaseIterable, Identifiable {
        case spot
        case manual

        var id: Self { self }

        var title: String {
            switch self {
            case .spot: "Spot Price"
            case .manual: "Manual Price"
            }
        }
    }

    private enum TimeRange: String, CaseIterable, Identifiable {
        case day = "24H"
        case week = "7D"
        case month = "30D"
        case quarter = "90D"
        case all = "All"

        var id: Self { self }

        var days: String {
            switch self {
            case .day: "1"
            case .week: "7"
            case .month: "30"
            case .quarter: "90"
            case .all: "3650"
            }
        }
    }

    @ObservedObject var priceService: PriceService
    @ObservedObject var preferences: AppPreferences
    let accentColor: Color
    var showsOnlyConverter = false
    var onConverterModeChange: ((Bool) -> Void)?

    @State private var selectedRange: TimeRange = .day
    @State private var priceCoverageMessage: String?
    @State private var loadedPriceHistory: [HistoricalPricePoint] = []
    @State private var selectionPricePoints: [HistoricalPricePoint] = []
    @State private var loadedPriceRange: TimeRange?
    @State private var points: [HistoricalPricePoint] = []
    @State private var selectedPoint: HistoricalPricePoint?
    @State private var isLoading = false
    @State private var loadFailed = false
    @State private var chartPriceDomain: ClosedRange<Double> = 0...1
    @State private var rangeChange: Double?
    @State private var converterPriceModeRaw = ConverterPriceMode.spot.rawValue
    @State private var converterManualPrice = ""
    @State private var converterKAS = "1"
    @State private var converterUSD = ""
    @State private var converterUpdating = false
    @State private var converterSuppressUpdateFor: String?
    @State private var manualRateKAS = "1"
    @FocusState private var converterFieldFocused: Bool
    @State private var showingConverter = false
    @State private var converterSheetDetent: PresentationDetent = .fraction(0.54)
    @State private var activeConverterInput = "KAS"
    @State private var converterInputPrimed = true

    private var displayedPrice: Double? {
        selectedPoint?.priceUSD ?? priceService.price(for: .usd) ?? points.last?.priceUSD
    }

    @ViewBuilder
    var body: some View {
        if showsOnlyConverter {
            VStack(spacing: 18) {
                converterCard
                converterKeypad
            }
            .padding(.horizontal)
            .tint(accentColor)
            .task {
                await priceService.refresh(preferences: preferences)
            }
        } else {
            priceDetailBody
        }
    }

    private var priceDetailBody: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        HStack(spacing: 8) {
                            Image("KaspaLogo")
                                .resizable()
                                .scaledToFit()
                                .frame(width: 32, height: 32)

                            Text("Kaspa")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(changePeriodText)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    HStack(alignment: .center, spacing: 10) {
                        Text(priceText)
                            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .contentTransition(.numericText())

                        Spacer(minLength: 4)

                        Text(changeText)
                            .font(.title.weight(.semibold))
                            .foregroundStyle(changeColor)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(uiColor: .secondarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                )

                VStack(spacing: 16) {
                    HStack(spacing: 4) {
                        ForEach(TimeRange.allCases) { range in
                            Button {
                                selectedRange = range
                                selectedPoint = nil
                            } label: {
                                Text(range.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 7)
                                    .background(
                                        selectedRange == range ? accentColor.opacity(0.18) : .clear,
                                        in: Capsule()
                                    )
                                    .foregroundStyle(selectedRange == range ? accentColor : .secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    chartContent
                    if let priceCoverageMessage {
                        Text(priceCoverageMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ChartFreshnessNote(priceService: priceService)
                }
                .padding()
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))

                Button {
                    showingConverter = true
                } label: {
                    converterSummaryCard
                }
                .buttonStyle(.plain)
            }
            .padding()
        }
        .tint(accentColor)
        .sheet(isPresented: $showingConverter) {
            NavigationStack {
                VStack(spacing: 18) {
                    converterCard
                    converterKeypad
                }
                .padding(.horizontal)
            }
            .presentationDetents(
                [.fraction(0.54), .fraction(0.62)],
                selection: $converterSheetDetent
            )
            .presentationDragIndicator(.visible)
        }
        .task {
            await priceService.refresh(preferences: preferences)
        }
        .task(id: "\(selectedRange.rawValue):\(priceService.historyRevision)") {
            await loadHistory()
        }
        .onChange(of: priceService.lastUpdated) { _, _ in
            guard loadedPriceRange == selectedRange else { return }
            updatePriceChart()
        }
    }

    @ViewBuilder
    private var chartContent: some View {
        if isLoading && points.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, minHeight: 260)
        } else if loadFailed && points.isEmpty {
            ContentUnavailableView {
                Label("Chart Unavailable", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("Try Again") {
                    Task { await loadHistory() }
                }
            }
            .frame(minHeight: 260)
        } else if points.isEmpty {
            ContentUnavailableView("No Chart Data", systemImage: "chart.xyaxis.line")
                .frame(minHeight: 260)
        } else {
            priceChart
        }
    }

    private var converterPriceMode: ConverterPriceMode {
        ConverterPriceMode(rawValue: converterPriceModeRaw) ?? .spot
    }

    private var converterRate: Double? {
        switch converterPriceMode {
        case .spot:
            return priceService.price(for: .usd) ?? points.last?.priceUSD
        case .manual:
            guard let value = Double(converterManualPrice.replacingOccurrences(of: ",", with: "")), value.isFinite, value > 0 else {
                return nil
            }
            return value
        }
    }

    private var converterCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Currency Converter")
                    .font(.headline)
                Spacer()
                Picker("Price", selection: $converterPriceModeRaw) {
                    ForEach(ConverterPriceMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            if converterPriceMode == .manual {
                HStack(alignment: .bottom, spacing: 10) {
                    converterRateField(title: "KAS", text: $manualRateKAS)
                    Text("=")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 38, alignment: .center)
                    converterRateField(title: "USD", text: $converterManualPrice)
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                converterField(title: "KAS", text: $converterKAS)
                Image(systemName: "equal")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 38, alignment: .center)
                converterField(title: "USD", text: $converterUSD)
            }
        }
        .padding()
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .onAppear(perform: initializeConverter)
        .onChange(of: converterPriceModeRaw) { _, _ in
            resetConverterFields()
            let isManual = converterPriceMode == .manual
            withAnimation(.easeInOut(duration: 0.25)) {
                converterSheetDetent = isManual ? .fraction(0.62) : .fraction(0.54)
            }
            onConverterModeChange?(isManual)
        }
        .onChange(of: priceService.prices[.usd]) { _, _ in
            guard converterPriceMode == .spot else { return }
            initializeConverter()
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    converterFieldFocused = false
                }
            }
        }
    }

    private var converterSummaryCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("Currency Converter")
                    .font(.headline)
                Text(converterPriceMode == .spot ? "Spot Price" : "Manual Price")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.headline)
                .foregroundStyle(accentColor)
        }
        .padding()
        .background(
            Color(uiColor: .secondarySystemBackground),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
    }

    private var converterKeypad: some View {
        let keys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", ".", "0", "⌫"]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 12) {
            ForEach(keys, id: \.self) { key in
                Button { handleConverterKey(key) } label: {
                    Text(key)
                        .font(.title2.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom)
    }

    private func handleConverterKey(_ key: String) {
        let binding: Binding<String>
        switch activeConverterInput {
        case "USD": binding = $converterUSD
        case "manualUSD": binding = $converterManualPrice
        default: binding = $converterKAS
        }
        var value = converterInputPrimed && key != "⌫" ? "" : binding.wrappedValue
        converterInputPrimed = false
        if key == "⌫" { if !value.isEmpty { value.removeLast() } }
        else if key == "." { guard !value.contains(".") else { return }; value.append(key) }
        else { value.append(key) }
        if activeConverterInput == "KAS", converterPriceMode == .spot, value.isEmpty {
            value = "1"
            converterInputPrimed = true
        }
        value = formatTypedConverterValue(value)
        binding.wrappedValue = value
        if activeConverterInput == "manualUSD" {
            updateManualConversion()
            return
        }
        updateConverter(from: activeConverterInput, value: value)
    }

    private func converterField(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title == "USD" ? "USD Value" : (title == "KAS" ? preferences.network.currencySymbol : title))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                Text(text.wrappedValue.isEmpty ? (title == "KAS" ? "1" : "") : text.wrappedValue)
                    .foregroundStyle(text.wrappedValue.isEmpty ? .secondary : .primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                converterCursor(for: title)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture {
                activeConverterInput = title
                converterInputPrimed = true
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func converterRateField(title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title == "USD" ? "USD Price" : (title == "KAS" ? preferences.network.currencySymbol : title))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 0) {
                Text(text.wrappedValue.isEmpty ? (title == "USD" ? "" : "1") : text.wrappedValue)
                    .foregroundStyle(text.wrappedValue.isEmpty ? .secondary : .primary)
                if title == "USD" {
                    converterCursor(for: "manualUSD")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { if title == "USD" { activeConverterInput = "manualUSD"; converterInputPrimed = false } }
        }
        .frame(maxWidth: .infinity)
    }

    private func converterStaticRateField(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title == "KAS" ? preferences.network.currencySymbol : title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .frame(height: 38)
                .background(Color(uiColor: .tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func converterCursor(for input: String) -> some View {
        if activeConverterInput == input {
            TimelineView(.periodic(from: .now, by: 0.55)) { context in
                Rectangle()
                    .fill(accentColor)
                    .frame(width: 2, height: 21)
                    .opacity(Int(context.date.timeIntervalSinceReferenceDate / 0.55).isMultiple(of: 2) ? 1 : 0)
            }
        }
    }

    private func initializeConverter() {
        guard !converterUpdating, let rate = converterRate else {
            if converterPriceMode == .manual { converterUSD = "" }
            return
        }
        guard converterPriceMode == .spot else { return }
        converterUpdating = true
        let kas = Double(converterKAS.replacingOccurrences(of: ",", with: "")) ?? 1
        converterSuppressUpdateFor = "USD"
        converterUSD = formatUSDConverterValue(kas * rate)
        converterUpdating = false
    }

    private func resetConverterFields() {
        converterUpdating = true
        converterKAS = "1"
        converterUSD = ""
        converterManualPrice = ""
        converterSuppressUpdateFor = nil
        activeConverterInput = converterPriceMode == .manual ? "manualUSD" : "KAS"
        converterInputPrimed = true
        converterUpdating = false
    }

    private func updateConverter(from title: String, value: String) {
        guard !converterUpdating, let rate = converterRate, rate > 0,
              let amount = Double(value.replacingOccurrences(of: ",", with: "")), amount.isFinite else { return }
        converterUpdating = true
        if title == "KAS" {
            converterSuppressUpdateFor = "USD"
            converterUSD = converterPriceMode == .manual
                ? formatManualNumber(amount * rate)
                : formatUSDConverterValue(amount * rate)
        } else {
            converterSuppressUpdateFor = "KAS"
            converterKAS = formatKASConverterValue(amount / rate)
        }
        converterUpdating = false
    }

    private func updateManualConversion() {
        guard converterPriceMode == .manual,
              let rate = converterRate,
              rate > 0,
              let kas = Double(converterKAS.replacingOccurrences(of: ",", with: "")),
              kas.isFinite else {
            converterUSD = ""
            return
        }
        converterUpdating = true
        converterSuppressUpdateFor = "USD"
        converterUSD = formatManualNumber(kas * rate)
        converterUpdating = false
    }

    private func formatKASConverterValue(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.automatic).precision(.fractionLength(0...8)))
    }

    private func formatUSDConverterValue(_ value: Double) -> String {
        value.formatted(
            .number.locale(Locale(identifier: "en_US_POSIX")).grouping(.automatic)
                .precision(.fractionLength(5))
        )
    }

    private func formatManualNumber(_ value: Double) -> String {
        value.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.automatic).precision(.fractionLength(0...8)))
    }

    private func formatTypedConverterValue(_ value: String) -> String {
        let raw = value.replacingOccurrences(of: ",", with: "")
        guard !raw.isEmpty else { return "" }

        let components = raw.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let rawInteger = String(components[0])
        guard rawInteger.allSatisfy({ $0.isNumber }) else { return value }

        let trimmedInteger = rawInteger.drop(while: { $0 == "0" })
        let integer = trimmedInteger.isEmpty ? "0" : String(trimmedInteger)
        let groupedInteger = stride(from: integer.count, to: 0, by: -3)
            .reversed()
            .map { end -> String in
                let start = max(0, end - 3)
                let startIndex = integer.index(integer.startIndex, offsetBy: start)
                let endIndex = integer.index(integer.startIndex, offsetBy: end)
                return String(integer[startIndex..<endIndex])
            }
            .joined(separator: ",")

        guard components.count == 2 else { return groupedInteger }
        let fraction = String(components[1].prefix(8))
        guard fraction.allSatisfy({ $0.isNumber }) else { return value }
        return "\(groupedInteger).\(fraction)"
    }

    private var priceChart: some View {
        Chart {
            ForEach(PriceChartSelection.renderedPoints(sampled: points, selected: selectedPoint)) { point in
                AreaMark(
                    x: .value("Time", point.timestamp),
                    yStart: .value("Baseline", priceDomain.lowerBound),
                    yEnd: .value("Price", point.priceUSD)
                )
                .foregroundStyle(
                    LinearGradient(
                        colors: [accentColor.opacity(0.28), accentColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("Time", point.timestamp),
                    y: .value("Price", point.priceUSD)
                )
                .foregroundStyle(accentColor)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))
            }

            if let latestPoint = points.last {
                PointMark(
                    x: .value("Latest Time", latestPoint.timestamp),
                    y: .value("Latest Price", latestPoint.priceUSD)
                )
                .foregroundStyle(accentColor)
                .symbolSize(34)
            }

            if let selectedPoint {
                RuleMark(x: .value("Selected Time", selectedPoint.timestamp))
                    .foregroundStyle(accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))

                PointMark(
                    x: .value("Selected Time", selectedPoint.timestamp),
                    y: .value("Selected Price", selectedPoint.priceUSD)
                )
                .foregroundStyle(accentColor)
                .symbolSize(55)
                .annotation(
                    position: .top,
                    spacing: 10,
                    overflowResolution: AnnotationOverflowResolution(
                        x: .fit(to: .chart),
                        y: .disabled
                    )
                ) {
                    Text(selectedDate(selectedPoint.timestamp))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                        .overlay {
                            Capsule()
                                .stroke(Color.primary.opacity(0.12), lineWidth: 0.5)
                        }
                }
            }
        }
        .chartYScale(domain: priceDomain)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.4, dash: [2, 3]))
                    .foregroundStyle(.secondary.opacity(0.14))
                AxisTick(length: 4, stroke: StrokeStyle(lineWidth: 0.8))
                    .foregroundStyle(.secondary.opacity(0.32))
                AxisValueLabel {
                    if let date = value.as(Date.self) {
                        Text(axisDate(date))
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.7, dash: [2, 3]))
                    .foregroundStyle(.secondary.opacity(0.30))
                AxisTick(length: 4, stroke: StrokeStyle(lineWidth: 0.8))
                    .foregroundStyle(.secondary.opacity(0.32))
                AxisValueLabel {
                    if let price = value.as(Double.self) {
                        Text(price.formatted(
                            .currency(code: "USD").precision(.fractionLength(2...4))
                        ))
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { gesture in
                                guard let plotFrameAnchor = proxy.plotFrame else { return }
                                let plotFrame = geometry[plotFrameAnchor]
                                let xPosition = gesture.location.x - plotFrame.origin.x
                                guard xPosition >= 0,
                                      xPosition <= plotFrame.width,
                                      let date: Date = proxy.value(atX: xPosition) else { return }
                                let nearest = nearestPoint(to: date)
                                if nearest != selectedPoint {
                                    selectedPoint = nearest
                                }
                            }
                            .onEnded { _ in selectedPoint = nil }
                    )
            }
        }
        .frame(height: 280)
        .accessibilityLabel("Kaspa price chart")
    }

    private var priceText: String {
        guard let displayedPrice else { return "—" }
        return displayedPrice.formatted(
            .currency(code: "USD").precision(.fractionLength(4))
        )
    }

    private var change: Double? {
        rangeChange
    }

    private var changePeriodText: String {
        selectedRange == .all ? "All-Time Change" : "\(selectedRange.rawValue) Change"
    }

    private var changeText: String {
        guard let change else { return "—" }
        let prefix = change > 0 ? "+" : ""
        return prefix + change.formatted(.number.precision(.fractionLength(2))) + "%"
    }

    private var changeColor: Color {
        guard let change else { return .secondary }
        if change > 0 { return .green }
        if change < 0 { return .red }
        return .secondary
    }

    private var priceDomain: ClosedRange<Double> {
        chartPriceDomain
    }

    private func calculatedPriceDomain(
        for points: [HistoricalPricePoint]
    ) -> ClosedRange<Double> {
        let values = points.map(\.priceUSD)
        guard let minimum = values.min(), let maximum = values.max() else { return 0...1 }
        if minimum == maximum {
            let padding = max(abs(minimum) * 0.01, 0.0001)
            return (minimum - padding)...(maximum + padding)
        }
        let padding = (maximum - minimum) * 0.08
        return max(0, minimum - padding)...(maximum + padding)
    }

    private func loadHistory() async {
        loadedPriceRange = nil
        priceCoverageMessage = nil
        rangeChange = nil
        isLoading = true
        loadFailed = false
        selectedPoint = nil
        do {
            let loaded = try await priceService.cachedHistoricalUSDPrices(days: selectedRange.days, includeCurrentPrice: false, includeBoundaryPoint: true)
            guard !Task.isCancelled else { return }
            loadedPriceHistory = loaded
            loadedPriceRange = selectedRange
            updatePriceChart()
            loadFailed = false
        } catch {
            guard !Task.isCancelled else { return }
            points = []
            selectionPricePoints = []
            chartPriceDomain = 0...1
            rangeChange = nil
            loadFailed = true
        }
        isLoading = false
    }

    private func updatePriceChart() {
        let previousEndpoint = points.last
        let available = ChartLivePriceSeries.points(
            history: loadedPriceHistory, quote: priceService.price(for: .usd), quoteTimestamp: priceService.lastUpdated
        )
        let now = Date()
        let start = selectedRange == .all ? nil
            : Double(selectedRange.days).map { now.addingTimeInterval(-$0 * 86_400) }
        let window = ChartHistoryWindow.prepare(
            prices: available, start: start, now: now,
            maximumGap: selectedRange == .day ? 2 * 60 * 60 : 36 * 60 * 60
        )
        let loaded = window.points
        selectionPricePoints = loaded
        priceCoverageMessage = window.isComplete ? nil
            : "Price history is incomplete for this period. Change unavailable."
        points = PortfolioChartBuilder.downsampledPrices(loaded, maximumCount: 160)
        chartPriceDomain = calculatedPriceDomain(for: loaded)
        if window.isComplete, let first = loaded.first?.priceUSD, let last = loaded.last?.priceUSD, first > 0 {
            rangeChange = ((last - first) / first) * 100
        } else {
            rangeChange = nil
        }
        if let selectedPoint {
            self.selectedPoint = selectedPoint == previousEndpoint ? selectionPricePoints.last
                : PriceChartSelection.nearestPoint(to: selectedPoint.timestamp, in: selectionPricePoints)
        }
    }

    private func nearestPoint(to date: Date) -> HistoricalPricePoint? {
        PriceChartSelection.nearestPoint(to: date, in: selectionPricePoints)
    }

    private func axisDate(_ date: Date) -> String {
        switch selectedRange {
        case .day:
            date.formatted(.dateTime.hour().minute())
        case .week, .month:
            date.formatted(.dateTime.month(.abbreviated).day())
        case .quarter, .all:
            date.formatted(.dateTime.month(.abbreviated).year(.twoDigits))
        }
    }

    private func selectedDate(_ date: Date) -> String {
        if selectedRange == .day {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct PortfolioTransactionDraft {
    let portfolioID: UUID
    let type: PortfolioTransactionType
    let kasAmount: Double
    let kasPriceUSD: Double
    let feeUSD: Double
    let timestamp: Date
    let notes: String
}

private struct PortfolioTransactionDetail: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var priceService: PriceService
    @EnvironmentObject private var preferences: AppPreferences
    @State private var showingDeleteConfirmation = false

    let transaction: PortfolioTransaction
    let portfolioName: String
    let accentColor: Color
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Transaction") {
                    LabeledContent("Portfolio", value: portfolioName)
                    LabeledContent("Type", value: transaction.type)
                    LabeledContent("Amount", value: kasAmountText)
                    if transactionType == .buy || transactionType == .sell {
                        LabeledContent("Price", value: kasPriceText)
                    }
                    LabeledContent("Fee", value: feeText)
                    LabeledContent("Total Value", value: totalValueText)
                }

                Section("Performance") {
                    LabeledContent("Current Value", value: currentValueText)
                    LabeledContent("Percent Change") {
                        Text(percentChangeText)
                            .foregroundStyle(percentChangeColor)
                    }
                }

                Section("Date & Time") {
                    LabeledContent(
                        "Date",
                        value: transaction.timestamp.formatted(date: .abbreviated, time: .omitted)
                    )
                    LabeledContent(
                        "Time",
                        value: transaction.timestamp.formatted(date: .omitted, time: .shortened)
                    )
                }

                if !transaction.notes.isEmpty {
                    Section("Notes") {
                        Text(transaction.notes)
                    }
                }

                Section {
                    Button("Edit Transaction") {
                        onEdit()
                    }
                    .foregroundStyle(accentColor)

                    Button("Delete Transaction", role: .destructive) {
                        showingDeleteConfirmation = true
                    }
                }
            }
            .navigationTitle("Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .tint(accentColor)
            .confirmationDialog(
                "Delete Transaction?",
                isPresented: $showingDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete Transaction", role: .destructive) {
                    onDelete()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This transaction will be permanently removed from this device.")
            }
        }
    }

    private var kasAmountText: String {
        transaction.kasAmount.formatted(.number.grouping(.automatic)) + " \(preferences.network.currencySymbol)"
    }

    private var kasPriceText: String {
        transaction.kasPriceUSD.formatted(
            .currency(code: "USD").precision(.fractionLength(4))
        )
    }

    private var totalValueText: String {
        (transaction.kasAmount * transaction.kasPriceUSD).formatted(.currency(code: "USD"))
    }

    private var currentValue: Double? {
        guard let currentPrice = priceService.price(for: .usd),
              currentPrice.isFinite,
              currentPrice > 0 else {
            return nil
        }
        return transaction.kasAmount * currentPrice
    }

    private var currentValueText: String {
        guard let currentValue else { return "—" }
        return currentValue.formatted(.currency(code: "USD"))
    }

    private var percentChange: Double? {
        let originalValue = transaction.kasAmount * transaction.kasPriceUSD
        guard originalValue.isFinite,
              originalValue > 0,
              let currentValue else {
            return nil
        }

        let change = ((currentValue - originalValue) / originalValue) * 100
        return change.isFinite ? change : nil
    }

    private var percentChangeText: String {
        guard let percentChange else { return "—" }
        return percentChange.formatted(
            .number
                .sign(strategy: .always())
                .precision(.fractionLength(2))
        ) + "%"
    }

    private var percentChangeColor: Color {
        guard let percentChange else { return .secondary }
        if percentChange > 0 { return .green }
        if percentChange < 0 { return .red }
        return .secondary
    }

    private var transactionType: PortfolioTransactionType? {
        PortfolioTransactionType(rawValue: transaction.type)
    }

    private var feeText: String {
        transaction.feeUSD.formatted(.currency(code: "USD"))
    }
}

private struct PortfolioCSVImportPreviewView: View {
    let preview: PortfolioCSVImportPreview
    let portfolioName: String
    let accentColor: Color
    let onCancel: () -> Void
    let onImport: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Portfolio", value: portfolioName)
                    LabeledContent("File", value: preview.fileName)
                }

                Section("Import Summary") {
                    LabeledContent("Ready", value: preview.transactions.count.formatted())
                    LabeledContent("Duplicates", value: preview.duplicateCount.formatted())
                    LabeledContent("Rejected", value: preview.issues.count.formatted())
                }

                if !preview.issues.isEmpty {
                    Section("Rejected Rows") {
                        ForEach(preview.issues) { issue in
                            LabeledContent("Row \(issue.lineNumber)") {
                                Text(issue.message)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Import Transactions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Import", action: onImport)
                        .disabled(preview.transactions.isEmpty)
                }
            }
            .tint(accentColor)
        }
    }
}

private struct PortfolioTransactionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var priceService: PriceService

    let accounts: [PortfolioAccount]
    let initialPortfolioID: UUID?
    let transaction: PortfolioTransaction?
    let availableHoldingsByPortfolio: [UUID: Double]
    let accentColor: Color
    let onSave: (PortfolioTransactionDraft) throws -> Void
    let quickAdd: UTXOPortfolioQuickAddRequest?

    @State private var dateConfirmed = false
    @State private var saveError: String?
    @State private var priceLookupFinished = false
    @State private var portfolioID: UUID?
    @State private var transactionType: PortfolioTransactionType = .buy
    @State private var kasAmount: Double?
    @State private var kasPriceUSD: Double?
    @State private var feeUSD: Double
    @State private var timestamp = Date()
    @State private var notes = ""
    @State private var hasEditedPrice = false

    init(
        accounts: [PortfolioAccount],
        initialPortfolioID: UUID?,
        transaction: PortfolioTransaction? = nil,
        availableHoldingsByPortfolio: [UUID: Double],
        accentColor: Color,
        quickAdd: UTXOPortfolioQuickAddRequest? = nil,
        onSave: @escaping (PortfolioTransactionDraft) throws -> Void
    ) {
        self.accounts = accounts
        self.initialPortfolioID = initialPortfolioID
        self.transaction = transaction
        self.availableHoldingsByPortfolio = availableHoldingsByPortfolio
        self.accentColor = accentColor
        self.onSave = onSave
        self.quickAdd = quickAdd
        _dateConfirmed = State(initialValue: quickAdd == nil || quickAdd?.date != nil)
        _portfolioID = State(initialValue: transaction?.portfolioID ?? initialPortfolioID ?? accounts.first?.id)
        _transactionType = State(
            initialValue: transaction.flatMap { PortfolioTransactionType(rawValue: $0.type) } ?? .buy
        )
        _kasAmount = State(initialValue: transaction?.kasAmount ?? quickAdd?.utxo.amountKas)
        _kasPriceUSD = State(initialValue: transaction?.kasPriceUSD)
        _feeUSD = State(initialValue: transaction?.feeUSD ?? 0)
        _timestamp = State(initialValue: transaction?.timestamp ?? quickAdd?.date ?? Date())
        _notes = State(initialValue: transaction?.notes ?? quickAdd?.notes ?? "")
        _hasEditedPrice = State(initialValue: transaction != nil)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Transaction") {
                    if initialPortfolioID == nil {
                        Picker("Portfolio", selection: $portfolioID) {
                            ForEach(accounts) { account in
                                Text(account.name).tag(account.id as UUID?)
                            }
                        }
                    }

                    Picker("Type", selection: $transactionType) {
                        ForEach(PortfolioTransactionType.allCases) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }

                    LabeledContent("Amount") {
                        TextField(
                            "0",
                            value: $kasAmount,
                            format: .number
                                .grouping(.automatic)
                                .precision(.fractionLength(0...8))
                        )
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.decimalPad)
                    }

                    if transactionType == .buy || transactionType == .sell {
                        LabeledContent("Price") {
                            TextField(
                                "$0.0000",
                                value: editablePrice,
                                format: .currency(code: "USD")
                                    .precision(.fractionLength(4))
                            )
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.decimalPad)
                        }
                    }

                    LabeledContent("Fee") {
                        TextField(
                            "$0.00",
                            value: $feeUSD,
                            format: .currency(code: "USD")
                                .precision(.fractionLength(2))
                        )
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.decimalPad)
                    }

                    if priceLookupFinished,
                       transactionType == .buy || transactionType == .sell,
                       (kasPriceUSD ?? 0) <= 0 {
                        Text("Price unavailable for this date. Enter the KAS price manually.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if let saveError {
                        Text(saveError).font(.footnote).foregroundStyle(.red)
                    }
                    LabeledContent("Total Value", value: totalValueText)

                    if exceedsAvailableHoldings {
                        Text("Amount exceeds available holdings.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section("Date & Time") {
                    if quickAdd != nil, quickAdd?.date == nil {
                        Text("Transaction date unavailable. Choose the date and time, then confirm below.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Toggle("Use selected date and time", isOn: $dateConfirmed)
                    }
                    DatePicker(
                        "Date",
                        selection: $timestamp,
                        in: transactionDateRange,
                        displayedComponents: .date
                    )
                    DatePicker(
                        "Time",
                        selection: $timestamp,
                        in: transactionDateRange,
                        displayedComponents: .hourAndMinute
                    )
                }

                Section("Notes") {
                    TextField("Optional notes", text: $notes, axis: .vertical)
                        .lineLimit(1...6)
                }
            }
            .navigationTitle(transaction == nil ? "New Transaction" : "Edit Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard let portfolioID, let kasAmount else { return }
                        let savedPrice = kasPriceUSD ?? 0
                        do {
                            try onSave(
                                PortfolioTransactionDraft(
                                    portfolioID: portfolioID,
                                    type: transactionType,
                                    kasAmount: kasAmount,
                                    kasPriceUSD: savedPrice,
                                    feeUSD: max(0, feeUSD),
                                    timestamp: timestamp,
                                    notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
                                )
                            )
                            dismiss()
                        } catch {
                            saveError = "Could not save the transaction. Please try again."
                        }
                    }
                    .disabled(!canSave)
                }
            }
            .tint(accentColor)
            .task {
                await priceService.refresh(preferences: preferences)
            }
            .onChange(of: priceService.prices) { _, _ in
                populateCurrentPriceIfNeeded()
            }
            .onChange(of: timestamp) { oldValue, newValue in
                if oldValue != newValue {
                    hasEditedPrice = false
                    kasPriceUSD = nil
                }
            }
            .onChange(of: transactionType) { oldValue, newValue in
                if oldValue != newValue {
                    hasEditedPrice = false
                }
            }
            .task(id: automaticPriceRequestID) {
                await populateAutomaticPriceIfNeeded()
            }
        }
    }

    private var canSave: Bool {
        guard dateConfirmed, portfolioID != nil, let kasAmount else { return false }
        let hasValidPrice = transactionType == .transferIn || transactionType == .transferOut ||
            (kasPriceUSD ?? 0) > 0
        return kasAmount > 0 && hasValidPrice && !exceedsAvailableHoldings
    }

    private var transactionDateRange: ClosedRange<Date> {
        let calendar = Calendar.current
        let earliestDate = calendar.date(
            from: DateComponents(year: 2022, month: 6, day: 1)
        ) ?? .distantPast
        return earliestDate...Date()
    }

    private var exceedsAvailableHoldings: Bool {
        guard transactionType == .sell || transactionType == .transferOut,
              let portfolioID,
              let kasAmount else { return false }
        return kasAmount > (availableHoldingsByPortfolio[portfolioID] ?? 0)
    }

    private var totalValueText: String {
        guard let kasAmount, let kasPriceUSD else { return "$0.00" }
        return (kasAmount * kasPriceUSD).formatted(.currency(code: "USD"))
    }

    private var editablePrice: Binding<Double?> {
        Binding(
            get: { kasPriceUSD },
            set: { newValue in
                kasPriceUSD = newValue
                hasEditedPrice = true
            }
        )
    }

    private func populateCurrentPriceIfNeeded() {
        guard !hasEditedPrice,
              Calendar.current.isDate(timestamp, inSameDayAs: Date()),
              let livePrice = priceService.price(for: .usd) else { return }
        kasPriceUSD = livePrice
    }

    private var automaticPriceRequestID: String {
        return "\(transactionType.rawValue):\(timestamp.timeIntervalSince1970)"
    }

    private func populateAutomaticPriceIfNeeded() async {
        priceLookupFinished = false
        defer { priceLookupFinished = true }
        guard !hasEditedPrice else { return }
        // Never retain a different date's automatic price while looking up a
        // new one. Manual entries remain protected by hasEditedPrice.
        kasPriceUSD = transactionType == .buy || transactionType == .sell ? nil : 0

        let requestedTimestamp = timestamp
        let now = Date()
        if Calendar.current.isDate(requestedTimestamp, inSameDayAs: now) {
            populateCurrentPriceIfNeeded()
            return
        }

        let elapsedDays = Calendar.current.dateComponents(
            [.day],
            from: requestedTimestamp,
            to: now
        ).day ?? 1
        let prices = try? await priceService.historicalUSDPrices(
            days: String(max(1, elapsedDays + 1))
        )

        guard !Task.isCancelled,
              !hasEditedPrice,
              timestamp == requestedTimestamp else { return }

        let historicalPrice = PortfolioTransactionPriceResolver.automaticPrice(
            at: requestedTimestamp,
            now: now,
            livePrice: priceService.price(for: .usd),
            historicalPrices: prices ?? []
        )
        if let historicalPrice {
            kasPriceUSD = historicalPrice
        } else {
            kasPriceUSD = transactionType == .buy || transactionType == .sell ? nil : 0
        }
    }
}

private struct PortfolioAccountDraft {
    let name: String
    let accentName: String
}

private struct PortfolioAccountEditor: View {
    private static let colors = ["teal", "blue", "indigo", "orange", "red"]

    @Environment(\.dismiss) private var dismiss

    let account: PortfolioAccount?
    let onSave: (PortfolioAccountDraft) -> Void

    @State private var name: String
    @State private var accentName: String

    init(account: PortfolioAccount?, onSave: @escaping (PortfolioAccountDraft) -> Void) {
        self.account = account
        self.onSave = onSave
        _name = State(initialValue: account?.name ?? "")
        _accentName = State(initialValue: account?.accentName == "purple" ? "red" : account?.accentName ?? "teal")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Account") {
                    TextField("Name", text: $name)
                        .textInputAutocapitalization(.words)
                }

                Section("Color") {
                    HStack {
                        ForEach(Self.colors, id: \.self) { colorName in
                            Button {
                                accentName = colorName
                            } label: {
                                Circle()
                                    .fill(color(for: colorName))
                                    .frame(width: 30, height: 30)
                                    .overlay {
                                        if accentName == colorName {
                                            Image(systemName: "checkmark")
                                                .font(.caption.bold())
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(colorName.capitalized)
                            .accessibilityAddTraits(accentName == colorName ? .isSelected : [])
                        }
                    }
                }
            }
            .navigationTitle(account == nil ? "New Portfolio" : "Edit Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(
                            PortfolioAccountDraft(
                                name: trimmedName,
                                accentName: accentName
                            )
                        )
                        dismiss()
                    }
                    .disabled(trimmedName.isEmpty)
                }
            }
        }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func color(for name: String) -> Color {
        switch name {
        case "blue": .blue
        case "indigo": .indigo
        case "orange": .orange
        case "red", "purple": .red
        default: Color(red: 0.20, green: 0.62, blue: 0.57)
        }
    }
}


struct UTXOPortfolioQuickAddRequest: Identifiable {
    let id = UUID()
    let utxo: WalletUTXO
    let profile: WalletProfile
    let notes: String
    var date: Date?
}

struct UTXOPortfolioQuickAddView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \PortfolioAccount.createdAt) private var accounts: [PortfolioAccount]
    @Query private var transactions: [PortfolioTransaction]
    let request: UTXOPortfolioQuickAddRequest
    @State private var prepared: UTXOPortfolioQuickAddRequest?
    @State private var selectedID: UUID?
    @State private var loading = true

    private var teal: Color { Color(red: 0.18, green: 0.68, blue: 0.62) }

    var body: some View {
        Group {
            if let prepared, let selectedID,
               let account = accounts.first(where: { $0.id == selectedID }) {
                PortfolioTransactionEditor(
                    accounts: accounts, initialPortfolioID: selectedID,
                    availableHoldingsByPortfolio: Dictionary(uniqueKeysWithValues: accounts.map { account in
                        (account.id, PortfolioHoldingSummary(transactions: transactions.filter {
                            $0.portfolioID == account.id
                        }).holdings)
                    }),
                    accentColor: color(for: account), quickAdd: prepared
                ) { draft in
                    guard accounts.contains(where: { $0.id == draft.portfolioID }) else {
                        throw CocoaError(.validationMissingMandatoryProperty)
                    }
                    let entry = PortfolioTransaction(
                        portfolioID: draft.portfolioID, type: draft.type.rawValue,
                        kasAmount: draft.kasAmount, kasPriceUSD: draft.kasPriceUSD,
                        timestamp: draft.timestamp, notes: draft.notes, feeUSD: draft.feeUSD
                    )
                    modelContext.insert(entry)
                    do { try modelContext.save() }
                    catch { modelContext.delete(entry); throw error }
                }
            } else {
                NavigationStack {
                    List {
                        if accounts.isEmpty {
                            Text("No portfolios available. Create a portfolio in the Portfolio tab first.")
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(accounts) { account in
                                Button {
                                    selectedID = account.id
                                } label: {
                                    Label(account.name, systemImage: account.iconName)
                                        .foregroundStyle(color(for: account))
                                }
                                .disabled(loading)
                            }
                        }
                        if loading, !accounts.isEmpty {
                            ProgressView("Looking up transaction date…")
                        }
                    }
                    .navigationTitle("Select Portfolio")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { dismiss() }
                        }
                    }
                }
                .tint(teal)
            }
        }
        .presentationDetents(
            prepared != nil && accounts.contains(where: { $0.id == selectedID })
                ? [.large] : [.fraction(0.4)]
        )
        .task {
            var result = request
            if result.date == nil, !accounts.isEmpty,
               let network = KaspaNetwork(rawValue: request.profile.network.lowercased()) {
                do {
                    let (data, response) = try await URLSession.shared.data(for:
                        KaspaIndexerAPI.transaction(id: request.utxo.txID, network: network))
                    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                        throw URLError(.badServerResponse)
                    }
                    let transaction = try JSONDecoder().decode(IndexedTransaction.self, from: data)
                    guard transaction.transactionID?.lowercased() == request.utxo.txID.lowercased(),
                          let milliseconds = transaction.acceptingBlockTime ?? transaction.blockTime,
                          milliseconds > 0 else { throw URLError(.cannotParseResponse) }
                    result.date = Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
                } catch {
                    // The shared editor requires explicit date confirmation when lookup fails.
                    result.date = nil
                }
            }
            guard !Task.isCancelled else { return }
            prepared = result
            loading = false
        }
    }

    private func color(for account: PortfolioAccount) -> Color {
        switch account.accentName {
        case "blue": .blue
        case "indigo": .indigo
        case "orange": .orange
        case "red", "purple": .red
        default: teal
        }
    }
}


private struct ChartFreshnessNote: View {
    @ObservedObject var priceService: PriceService
    @State private var fallbackNoticeExpired = false

    var body: some View {
        Group {
            if let message = priceService.chartFreshnessMessage(includingFallbackNotice: !fallbackNoticeExpired) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: priceService.historicalRefreshWarning) {
            fallbackNoticeExpired = false
            guard priceService.historicalRefreshWarning == PriceService.historyFallbackNotice else { return }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            fallbackNoticeExpired = true
        }
    }
}


/// Keep the headline's footprint stable as selected values change digit count.
struct PortfolioValueRow: View {
    let valueText: String
    let changeText: String
    let changeColor: Color
    @ScaledMetric(relativeTo: .largeTitle) private var rowHeight: CGFloat = 41

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(valueText)
                .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            Spacer(minLength: 4)
            Text(changeText)
                .font(.title.weight(.semibold))
                .foregroundStyle(changeColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(height: rowHeight)
    }
}

/// Position the selection bubble without contributing to Chart's plot layout.
private struct ChartSelectionBubbleLayout: Layout {
    let anchor: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let bubble = subviews.first else { return }
        let size = bubble.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        let x = min(max(bounds.minX + anchor.x, bounds.minX + size.width / 2), bounds.maxX - size.width / 2)
        let y = min(max(bounds.minY + anchor.y - 10 - size.height / 2,
                        bounds.minY + size.height / 2), bounds.maxY - size.height / 2)
        bubble.place(at: CGPoint(x: x, y: y), anchor: .center,
                     proposal: ProposedViewSize(width: size.width, height: size.height))
    }
}
