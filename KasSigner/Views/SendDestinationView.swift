import SwiftUI
import UIKit
import WebKit
import CryptoKit
import Combine

extension View {
    func sendStyleCard() -> some View {
        modifier(AppCardSurface())
    }
}

private extension SendTransactionType {
    var shortTitle: String {
        switch self {
        case .standard: "Standard"
        case .privacyFocused: "Privacy"
        case .decoy: "Decoy"
        }
    }
}

private struct SendAddressScanRequest: Identifiable {
    let id = UUID()
    let recipientID: UUID?
}

struct SendDestinationView: View {
    @Environment(\.dismiss) private var dismiss
    let profile: WalletProfile
    let selectedUTXOs: [WalletUTXO]
    let transactionType: SendTransactionType
    let sessionID: UUID
    @Binding var showingSendFlow: Bool
    var onTestnetBroadcast: ((String) -> Void)? = nil

    @State private var destinationAddress = ""
    @State private var amountText = ""
    @State private var usdAmountText = ""
    @State private var amountEntryUsesUSD = false
    @State private var additionalRecipients: [SendRecipientDraft] = []
    @State private var additionalRecipientValidity: [UUID: Bool] = [:]
    @State private var sendMax = false
    @State private var amountBeforeSendMax: String?
    @State private var selectedFee: SendFeeChoice = .normal
    @State private var customFeeText = ""
    @State private var labelDraft = SendLabelDraft()
    @State private var addressScanRequest: SendAddressScanRequest?
    @State private var unsignedPSKB: String?
    @State private var showingBuildError = false
    @State private var buildErrorMessage = ""
    @State private var isBuildingPSKB = false
    @State private var verifiedReview: VerifiedTransactionReview?
    @State private var changeOutputs: [PlannedChangeOutput] = []
    @State private var usesManualChangeAllocation = false
    @State private var resolvedChangeFeeSompi: UInt64?
    @State private var showingChangeAddressPicker = false
    @State private var showingCancelConfirmation = false
    @State private var livePlanTask: Task<Void, Never>?
    @State private var livePlanRevision = UUID()
    @State private var isResolvingLivePlan = false
    @State private var livePlanError: String?
    @State private var decoyFreshnessWarning: String?
    @State private var warnedDecoyAddresses: [String]?
    @State private var acknowledgedDecoyAddresses: [String]?
    @State private var isCheckingDecoyFreshness = false
    @State private var isRefreshingSendMaxFee = false
    @FocusState private var customFeeFieldFocused: Bool

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore
    @EnvironmentObject private var priceService: PriceService
    @State private var addressValidation: AddressValidationResult?
    @State private var isValidatingAddress = false
    @State private var addressValidationTask: Task<Void, Never>?

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    private var enteredAmountSompi: UInt64? {
        parseKasTextToSompi(amountText)
    }

    private var sendRecipients: [SendDraftRecipient]? {
        guard let primaryAmount = enteredAmountSompi else { return nil }
        var recipients = [SendDraftRecipient(address: destinationAddress, amountSompi: primaryAmount)]
        for recipient in additionalRecipients {
            guard let amount = parseKasTextToSompi(recipient.amountText), amount > 0 else {
                return nil
            }
            recipients.append(SendDraftRecipient(address: recipient.address, amountSompi: amount))
        }
        return recipients
    }

    private var totalRecipientSompi: UInt64? {
        sendRecipients?.reduce(into: UInt64?.some(0)) { total, recipient in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(recipient.amountSompi)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private func availableBalanceText(excludingRecipientID: UUID?) -> String {
        guard let selectedTotalSompi else {
            return "Available balance: Unavailable"
        }

        var otherAmountTexts: [String] = []
        if excludingRecipientID != nil {
            otherAmountTexts.append(amountText)
        }
        otherAmountTexts.append(contentsOf: additionalRecipients
            .filter { $0.id != excludingRecipientID }
            .map(\.amountText))

        var otherAmounts: [UInt64] = []
        for text in otherAmountTexts {
            let normalizedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedText.isEmpty {
                otherAmounts.append(0)
            } else if let amount = parseKasTextToSompi(normalizedText) {
                otherAmounts.append(amount)
            } else {
                return "Available balance: — \(preferences.network.currencySymbol)"
            }
        }

        var allocatedSompi: UInt64 = 0
        for amount in otherAmounts {
            let sum = allocatedSompi.addingReportingOverflow(amount)
            guard !sum.overflow else {
                return "Available balance: — \(preferences.network.currencySymbol)"
            }
            allocatedSompi = sum.partialValue
        }

        let remaining = selectedTotalSompi.subtractingReportingOverflow(allocatedSompi)
        guard !remaining.overflow else {
            return "Available balance: 0 \(preferences.network.currencySymbol)"
        }
        return "Available balance: \(formatKas(sompi: remaining.partialValue))"
    }

    private var destinationLooksValid: Bool {
        addressValidation?.valid == true && addressValidation?.network == preferences.network.rawValue
    }

    private var addressValidationMessage: String? {
        guard !destinationAddress.isEmpty else { return nil }

        if isValidatingAddress {
            return "Validating \(preferences.network.title) address..."
        }

        if destinationLooksValid {
            return "Valid \(preferences.network.title) address."
        }

        return addressValidation?.reason
            ?? "Invalid \(preferences.network.title) address."
    }

    private var selectedTotalSompi: UInt64? {
        selectedUTXOs.reduce(into: UInt64?.some(0)) { total, utxo in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(utxo.amount)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private var decoyMaxAmountSompi: UInt64? {
        guard let selectedTotalSompi,
              let feeSompi = requestedFeeSompi else { return nil }
        let minimumOtherChange: UInt64 = 200_700
        let afterFee = selectedTotalSompi.subtractingReportingOverflow(feeSompi)
        guard !afterFee.overflow else { return nil }
        let afterMinimumChange = afterFee.partialValue.subtractingReportingOverflow(minimumOtherChange)
        guard !afterMinimumChange.overflow else { return nil }
        return afterMinimumChange.partialValue / 2
    }

    private var amountLooksValid: Bool {
        guard let amount = totalRecipientSompi,
              let selectedTotalSompi,
              let requestedFeeSompi
        else {
            return false
        }

        let required = amount.addingReportingOverflow(requestedFeeSompi)
        return amount > 0
            && !required.overflow
            && required.partialValue <= selectedTotalSompi
    }

    private var selectedFeeRateSompiPerGram: Double? {
        guard let fee = syncService.feeEstimate else {
            return nil
        }

        switch selectedFee {
        case .normal:
            return fee.normalSompiPerGram

        case .custom:
            return nil
        }
    }

    private var liveFeeDescription: String {
        if selectedFee == .custom {
            return "Enter an exact fee in \(preferences.network.currencySymbol)."
        }

        guard let fee = syncService.feeEstimate,
              let requestedFeeSompi
        else {
            return "Connecting to node for live fee estimate..."
        }

        let feeAmount = formatKas(sompi: requestedFeeSompi)

        switch selectedFee {
        case .normal:
            return "Normal • \(feeAmount) • \(formatFeeRate(fee.normalSompiPerGram)) sompi/gram"

        case .custom:
            return ""
        }
    }

    private var customFeeSompi: UInt64? {
        parseKasTextToSompi(customFeeText)
    }

    private func estimatedNormalFee(rate: Double) -> UInt64? {
        let recipientCount = 1 + additionalRecipients.count
        let changeCount = sendMax ? 0 : max(1, changeOutputs.count)
        // Before valid addresses are entered, assume ordinary P2PK outputs.
        // P2SH scripts are one byte longer; the builder verifies the final scripts.
        let addresses = [destinationAddress] + additionalRecipients.map(\.address)
            + (sendMax ? [] : changeOutputs.map(\.address))
        var lengths = addresses.map { address in
            let normalized = address.lowercased()
            return normalized.hasPrefix("\(preferences.network.addressPrefix)p")
                || normalized.hasPrefix("\(preferences.network.addressPrefix)qy") ? 35 : 34
        }
        while lengths.count < recipientCount + changeCount { lengths.append(34) }
        return StandardSendFee.estimate(inputCount: selectedUTXOs.count,
            outputScriptLengths: lengths, rate: rate, kip22Inputs: profile.isKip22Wallet)
    }

    private var provisionalFeeSompi: UInt64? {
        switch selectedFee {
        case .custom:
            guard let customFeeSompi, customFeeSompi > 0 else {
                return nil
            }
            return customFeeSompi

        case .normal:
            guard let fee = syncService.feeEstimate,
                  fee.normalSompiPerGram > 0,
                  let selectedRate = selectedFeeRateSompiPerGram
            else {
                return nil
            }

            return estimatedNormalFee(rate: selectedRate)
        }
    }

    private var requestedFeeSompi: UInt64? {
        resolvedChangeFeeSompi ?? provisionalFeeSompi
    }

    private var maximumSendSompi: UInt64? {
        guard let selectedTotalSompi,
              let requestedFeeSompi
        else {
            return nil
        }

        let maximum = selectedTotalSompi.subtractingReportingOverflow(
            requestedFeeSompi
        )
        guard !maximum.overflow, maximum.partialValue > 0 else {
            return nil
        }
        return maximum.partialValue
    }

    private var availableChangeSompi: UInt64? {
        guard !sendMax,
              let selectedTotalSompi,
              let totalRecipientSompi,
              let requestedFeeSompi
        else { return sendMax ? 0 : nil }
        let required = totalRecipientSompi.addingReportingOverflow(requestedFeeSompi)
        guard !required.overflow, selectedTotalSompi >= required.partialValue else { return nil }
        return selectedTotalSompi - required.partialValue
    }

    private var feeLooksValid: Bool {
        guard selectedFee == .custom else { return true }
        guard let fee = customFeeSompi else { return false }
        return fee > 0
    }

    private var requiresLiveChangePlan: Bool {
        !sendMax
            && (transactionType != .standard
                || !additionalRecipients.isEmpty
                || usesManualChangeAllocation)
    }

    private var canContinue: Bool {
        let normalizedAddresses = ([destinationAddress] + additionalRecipients.map(\.address))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return destinationLooksValid
            && amountLooksValid
            && feeLooksValid
            && !isRefreshingSendMaxFee
            && !isCheckingDecoyFreshness
            && (transactionType == .standard || !sendMax)
            && (!requiresLiveChangePlan
                || (!isResolvingLivePlan
                    && livePlanError == nil
                    && resolvedChangeFeeSompi != nil))
            && additionalRecipients.allSatisfy {
                !$0.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (parseKasTextToSompi($0.amountText) ?? 0) > 0
                    && additionalRecipientValidity[$0.id] == true
            }
            && Set(normalizedAddresses).count == normalizedAddresses.count
    }

    var body: some View {
        presentationContent
    }

    private var baseContent: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 12) {
                        if transactionType == .decoy {
                            decoyFundingCard
                        }
                        destinationCards
                        if additionalRecipients.isEmpty {
                            amountCard
                        }
                        changeAddressCard
                        feeCard
                        labelCard
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                }
                .background(Color(.systemGroupedBackground))
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: selectedFee) { _, choice in
                    guard choice == .custom else {
                        customFeeFieldFocused = false
                        return
                    }

                    Task { @MainActor in
                        await Task.yield()
                        customFeeFieldFocused = true
                        try? await Task.sleep(for: .milliseconds(250))
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo("custom-fee-field", anchor: .center)
                        }
                    }
                }
            }

            Button {
                Task {
                    await buildFirstVerifiedPSKB()
                }
            } label: {
                if isBuildingPSKB {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                } else {
                    Text("Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canContinue || isBuildingPSKB)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.ultraThinMaterial)
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    showingCancelConfirmation = true
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
            }

            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("Destination & Amount")
                        .font(.headline)

                    Text(transactionType.shortTitle)
                        .font(.caption)
                        .fontWeight(.regular)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .background(Color(.systemGroupedBackground))
    }

    private var stateContent: some View {
        baseContent
        .onAppear {
            restoreSendSession()
        }
        .onDisappear {
            addressValidationTask?.cancel()
            livePlanTask?.cancel()
        }
        .onChange(of: selectedFee) { _, _ in
            persistSendSession()
            scheduleLivePlanResolution()
            updateSendMaxAmount()
        }
        .onChange(of: customFeeText) { _, _ in
            persistSendSession()
            scheduleLivePlanResolution()
            updateSendMaxAmount()
        }
        .onChange(of: destinationAddress) { _, _ in
            persistSendSession()
            scheduleLivePlanResolution()
        }
        .onChange(of: amountText) { _, _ in
            persistSendSession()
            scheduleLivePlanResolution()
        }
        .onChange(of: labelDraft) { _, _ in
            persistSendSession()
        }
        .onChange(of: sendMax) { _, enabled in
            if enabled {
                // A restored Max session already holds its earlier manual amount.
                if walletStore.sendSession(id: sessionID, profileID: profile.id)?.sendMax != true {
                    amountBeforeSendMax = amountText
                }
                amountText = ""
                usdAmountText = ""
            } else {
                amountText = amountBeforeSendMax ?? ""
                amountBeforeSendMax = nil
                syncUSDAmountFromKASIfNeeded()
            }
            persistSendSession()
            scheduleLivePlanResolution()
            Task { await refreshFeeEstimateForSendMode() }
        }
        .onChange(of: changeOutputs) { _, _ in
            persistSendSession()
            scheduleLivePlanResolution()
        }
        .onChange(of: additionalRecipients) { _, _ in
            if additionalRecipients.isEmpty == false {
                sendMax = false
                amountEntryUsesUSD = false
            }
            persistSendSession()
            scheduleLivePlanResolution()
        }
        .onChange(of: syncService.feeEstimate) { _, _ in
            scheduleLivePlanResolution()
            updateSendMaxAmount()
        }
    }

    private var presentationContent: some View {
        stateContent
        .sheet(item: $addressScanRequest) { scanRequest in
            QRScannerView { [scanRequest] scannedValue in
                guard addressScanRequest?.id == scanRequest.id else { return }
                let scanned = normalizedAddress(from: scannedValue)
                if let recipientID = scanRequest.recipientID,
                   let index = additionalRecipients.firstIndex(where: { $0.id == recipientID }) {
                    additionalRecipients[index].address = scanned
                } else if scanRequest.recipientID == nil {
                    destinationAddress = scanned
                    validateDestinationAddress(scanned)
                }
                addressScanRequest = nil
            }
        }
        .sheet(isPresented: $showingChangeAddressPicker) {
            ChangeAddressPickerView(
                profileID: profile.id,
                transactionType: transactionType,
                availableChangeSompi: availableChangeSompi ?? 0,
                matchingDecoySompi: enteredAmountSompi,
                selectedOutputs: $changeOutputs,
                resolvePlan: { outputs in
                    try await resolveChangePlan(outputs)
                },
                preparePrivacyPlan: { outputs in
                    guard destinationLooksValid,
                          enteredAmountSompi != nil,
                          provisionalFeeSompi != nil else {
                        throw SendVerificationError.allocationNeedsValidAmount
                    }
                    return try await resolveBalancedChangePlan(outputs)
                },
                completeStandardSelection: { outputs in
                    changeOutputs = outputs
                    usesManualChangeAllocation = true
                    resolvedChangeFeeSompi = nil
                    scheduleLivePlanResolution(immediately: true)
                },
                completePlan: { outputs, plan in
                    changeOutputs = outputs
                    usesManualChangeAllocation = true
                    resolvedChangeFeeSompi = plan.feeSompi
                    if transactionType == .decoy {
                        acknowledgedDecoyAddresses = outputs.map(\.id)
                    }
                }
            )
            .environmentObject(engine)
            .environmentObject(walletStore)
        }
        .alert("Transaction could not be built", isPresented: $showingBuildError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(buildErrorMessage)
        }
        .confirmationDialog(
            "Change address freshness",
            isPresented: Binding(
                get: { decoyFreshnessWarning != nil },
                set: { if !$0 { decoyFreshnessWarning = nil } }
            )
        ) {
            Button("Continue Anyway", role: .destructive) {
                guard warnedDecoyAddresses == changeOutputs.map(\.id) else {
                    decoyFreshnessWarning = nil
                    Task { await buildFirstVerifiedPSKB() }
                    return
                }
                acknowledgedDecoyAddresses = warnedDecoyAddresses
                decoyFreshnessWarning = nil
                Task { await buildFirstVerifiedPSKB() }
            }
            Button("Choose Change Addresses") {
                decoyFreshnessWarning = nil
                showingChangeAddressPicker = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(decoyFreshnessWarning ?? "")
        }
        .alert("Cancel transaction?", isPresented: $showingCancelConfirmation) {
            Button("Keep Editing", role: .cancel) {}
            Button("Cancel Transaction", role: .destructive) {
                cancelTransactionAndReturnToWallet()
            }
        } message: {
            Text(
                "This signing session and any unsigned transaction data "
                + "will be discarded. You’ll need to start over."
            )
        }
        .navigationDestination(item: $verifiedReview) { review in
            VerifiedTransactionReviewView(
                review: review,
                onTestnetBroadcast: onTestnetBroadcast,
                onComplete: {
                    verifiedReview = nil
                    showingSendFlow = false
                }
            )
        }
    }

    @ViewBuilder
    private var destinationCards: some View {
        destinationCard
        ForEach($additionalRecipients) { $recipient in
            AdditionalRecipientCard(
                recipient: $recipient,
                onRemove: { removeAdditionalRecipient(id: recipient.id) },
                onScan: {
                    addressScanRequest = SendAddressScanRequest(
                        recipientID: recipient.id
                    )
                },
                availableBalanceText: availableBalanceText(
                    excludingRecipientID: recipient.id
                ),
                amountWarning: recipient.id == additionalRecipients.last?.id
                    && totalRecipientSompi != nil && !amountLooksValid
                    ? "Amount plus fee must fit within the selected input total." : nil,
                isResolvingLivePlan: recipient.id == additionalRecipients.last?.id
                    && isResolvingLivePlan,
                livePlanError: recipient.id == additionalRecipients.last?.id
                    ? livePlanError : nil,
                onValidationChange: { isValid in
                    additionalRecipientValidity[recipient.id] = isValid
                }
            )
            .environmentObject(engine)
        }
    }

    private func removeAdditionalRecipient(id: UUID) {
        additionalRecipients.removeAll { $0.id == id }
        additionalRecipientValidity[id] = nil
    }

    @MainActor
    private func resolveChangePlan(
        _ outputs: [PlannedChangeOutput],
        feeSompiOverride: UInt64? = nil,
        feeRateOverride: Double? = nil
    ) async throws -> (outputs: [PlannedChangeOutput], plan: ChangeFeePlan) {
        guard let activeProfile = walletStore.profiles.first(
            where: { $0.id == profile.id }
        ) else {
            throw SendVerificationError.walletStateChanged
        }
        guard let recipients = sendRecipients,
              let feeSompi = feeSompiOverride ?? provisionalFeeSompi
        else {
            throw SendVerificationError.invalidFeeArithmetic
        }
        let draft = try SendDraft(
            profile: activeProfile,
            transactionType: transactionType,
            selectedUTXOs: selectedUTXOs,
            recipients: recipients,
            feeSompi: feeSompi,
            feeRateSompiPerGram: feeRateOverride ?? selectedFeeRateSompiPerGram ?? 0,
            usesExactFee: selectedFee == .custom,
            sendMax: false,
            changeOutputs: outputs
        )
        let plan = try await engine.planChangeOutputs(from: draft)
        guard plan.amountsSompi.count == outputs.count else {
            throw SendVerificationError.changeAmountMismatch
        }
        var resolvedOutputs = outputs
        for index in resolvedOutputs.indices {
            resolvedOutputs[index].amountSompi = plan.amountsSompi[index]
        }
        return (resolvedOutputs, plan)
    }

    @MainActor
    private func resolveBalancedChangePlan(
        _ selectedOutputs: [PlannedChangeOutput]
    ) async throws -> (outputs: [PlannedChangeOutput], plan: ChangeFeePlan) {
        guard let initialAvailable = availableChangeSompi,
              initialAvailable > 0 else {
            throw SendVerificationError.invalidFeeArithmetic
        }

        let split = try ChangeOutputPlanner.autoSplit(
            availableChangeSompi: initialAvailable,
            selectedOutputs: selectedOutputs,
            minimumOutputSompi: 66_900
        )
        return try await resolveChangePlan(split)
    }

    private func scheduleLivePlanResolution(immediately: Bool = false) {
        livePlanTask?.cancel()
        livePlanRevision = UUID()
        resolvedChangeFeeSompi = nil
        isResolvingLivePlan = false
        livePlanError = nil
        guard requiresLiveChangePlan,
              destinationLooksValid,
              enteredAmountSompi != nil,
              provisionalFeeSompi != nil
        else { return }

        let revision = livePlanRevision
        livePlanTask = Task { @MainActor in
            if !immediately {
                try? await Task.sleep(for: .milliseconds(300))
            }
            guard !Task.isCancelled, revision == livePlanRevision else { return }
            await resolveLivePlan(revision: revision)
        }
    }

    @MainActor
    private func resolveLivePlan(revision: UUID) async {
        guard revision == livePlanRevision,
              let selectedTotalSompi,
              let recipientTotal = totalRecipientSompi,
              let feeSompi = provisionalFeeSompi
        else { return }
        let required = recipientTotal.addingReportingOverflow(feeSompi)
        guard !required.overflow, selectedTotalSompi >= required.partialValue else {
            livePlanError = "The selected UTXOs cannot cover this transaction."
            return
        }

        isResolvingLivePlan = true
        defer {
            if revision == livePlanRevision {
                isResolvingLivePlan = false
            }
        }
        do {
            var outputs = changeOutputs
            if transactionType != .decoy,
               outputs.contains(where: { $0.amountSompi == 0 }) {
                outputs = try ChangeOutputPlanner.autoSplit(
                    availableChangeSompi: selectedTotalSompi - required.partialValue,
                    selectedOutputs: outputs,
                    minimumOutputSompi: 66_900
                )
            }
            let resolved = try await resolveChangePlan(outputs)
            guard !Task.isCancelled, revision == livePlanRevision else { return }
            resolvedChangeFeeSompi = resolved.plan.feeSompi
            livePlanError = nil
        } catch {
            guard !Task.isCancelled, revision == livePlanRevision else { return }
            resolvedChangeFeeSompi = nil
            livePlanError = error.localizedDescription
        }
    }

    @MainActor
    private func buildFirstVerifiedPSKB() async {
        guard !isBuildingPSKB else { return }
        isBuildingPSKB = true
        defer { isBuildingPSKB = false }

        if transactionType == .decoy,
           acknowledgedDecoyAddresses != changeOutputs.map(\.id) {
            guard !isCheckingDecoyFreshness else { return }
            isCheckingDecoyFreshness = true
            let checkedOutputs = changeOutputs
            let warning = await changeAddressFreshnessWarning(
                for: checkedOutputs,
                profileID: profile.id,
                walletStore: walletStore
            )
            isCheckingDecoyFreshness = false
            guard checkedOutputs.map(\.id) == changeOutputs.map(\.id) else { return }
            if let warning {
                warnedDecoyAddresses = checkedOutputs.map(\.id)
                decoyFreshnessWarning = warning
                return
            }
            acknowledgedDecoyAddresses = checkedOutputs.map(\.id)
        }

        let freshEstimate: FeeEstimate
        do {
            freshEstimate = try await engine.getFeeEstimate(
                nodeConfiguration: preferences.nodeConfiguration
            )
        } catch {
            showBuildError("Could not refresh the network fee. Try again before continuing. \(error.localizedDescription)")
            return
        }
        let freshFeeRate = selectedFee == .normal ? freshEstimate.normalSompiPerGram : 0
        let requestedFeeSompi: UInt64?
        if selectedFee == .custom {
            requestedFeeSompi = customFeeSompi
        } else if freshFeeRate.isFinite, freshFeeRate > 0 {
            requestedFeeSompi = estimatedNormalFee(rate: freshFeeRate)
        } else {
            requestedFeeSompi = nil
        }
        guard let requestedFeeSompi else {
            showBuildError(
                selectedFee == .custom
                    ? "Enter a valid custom fee."
                    : "A live fee estimate is not available yet."
            )
            return
        }

        let amountSompi: UInt64

        if sendMax {
            guard let selectedTotalSompi else {
                showBuildError("The selected UTXO total is invalid.")
                return
            }

            let maximum = selectedTotalSompi.subtractingReportingOverflow(
                requestedFeeSompi
            )
            guard !maximum.overflow, maximum.partialValue > 0 else {
                showBuildError("The selected UTXOs cannot cover this fee.")
                return
            }

            // Recompute at submission time so a stale text-field value can
            // never send the full input total without deducting the fee.
            amountSompi = maximum.partialValue
            amountText = formatPlainKas(sompi: amountSompi)
        } else {
            guard let enteredAmountSompi else {
                showBuildError("Enter a valid amount.")
                return
            }
            amountSompi = enteredAmountSompi
        }

        do {
            guard let activeProfile = walletStore.profiles.first(
                where: { $0.id == profile.id }
            ), activeProfile.network == preferences.network.rawValue else {
                throw SendVerificationError.walletStateChanged
            }

            var transactionFeeSompi = requestedFeeSompi
            var plannedChangeOutputs: [PlannedChangeOutput] = []
            var plannedAvailableChangeSompi = availableChangeSompi

            let requiresExplicitChangePlan = usesManualChangeAllocation
                || transactionType != .standard
                || !additionalRecipients.isEmpty

            if requiresExplicitChangePlan,
               !sendMax,
               let availableChangeSompi,
               availableChangeSompi > 0 {
                var outputsToResolve = changeOutputs
                if transactionType != .decoy,
                   outputsToResolve.contains(where: { $0.amountSompi == 0 }) {
                    outputsToResolve = try ChangeOutputPlanner.autoSplit(
                        availableChangeSompi: availableChangeSompi,
                        selectedOutputs: outputsToResolve,
                        minimumOutputSompi: 66_900
                    )
                }
                let resolved = try await resolveChangePlan(
                    outputsToResolve,
                    feeSompiOverride: requestedFeeSompi,
                    feeRateOverride: freshFeeRate
                )
                plannedChangeOutputs = resolved.outputs
                plannedAvailableChangeSompi = resolved.plan.availableChangeSompi
                transactionFeeSompi = resolved.plan.feeSompi
                changeOutputs = resolved.outputs
                resolvedChangeFeeSompi = resolved.plan.feeSompi
            }

            if requiresExplicitChangePlan,
               let plannedAvailableChangeSompi,
               plannedAvailableChangeSompi > 0 {
                guard !plannedChangeOutputs.isEmpty else {
                    throw ChangeOutputPlanningError.noOutputs
                }
                guard plannedChangeOutputs.count <= ChangeOutputPlanner.maximumOutputCount,
                      Set(plannedChangeOutputs.map(\.id)).count == plannedChangeOutputs.count
                else {
                    throw ChangeOutputPlanningError.duplicateAddress
                }
                var plannedTotal: UInt64 = 0
                for output in plannedChangeOutputs {
                    guard activeProfile.changeAddresses.indices.contains(output.addressIndex),
                          activeProfile.changeAddresses[output.addressIndex]
                            .caseInsensitiveCompare(output.address) == .orderedSame,
                          output.amountSompi > 0
                    else {
                        throw SendVerificationError.walletStateChanged
                    }
                    let addition = plannedTotal.addingReportingOverflow(output.amountSompi)
                    guard !addition.overflow else { throw SendVerificationError.invalidFeeArithmetic }
                    plannedTotal = addition.partialValue
                }
                guard plannedTotal == plannedAvailableChangeSompi else {
                    throw SendVerificationError.changeAmountMismatch
                }
            } else if requiresExplicitChangePlan && !plannedChangeOutputs.isEmpty {
                throw SendVerificationError.changeAmountMismatch
            }

            // The runtime calculates the final fee from the actual transaction.
            guard let recipients = sendRecipients else {
                throw SendDraftError.emptyDestination
            }
            guard recipients.allSatisfy({
                $0.address.lowercased().hasPrefix(preferences.network.addressPrefix)
            }) else {
                throw SendVerificationError.destinationMismatch
            }
            let draft = try SendDraft(
                profile: activeProfile,
                transactionType: transactionType,
                selectedUTXOs: selectedUTXOs,
                recipients: recipients,
                feeSompi: transactionFeeSompi,
                feeRateSompiPerGram: freshFeeRate,
                usesExactFee: selectedFee == .custom,
                sendMax: sendMax,
                changeOutputs: plannedChangeOutputs
            )

            let pskb = try await engine.buildUnsignedPSKB(from: draft)

            let summary = try await engine.summarizePSKB(pskb, network: preferences.network)

            guard let requiredFee = StandardSendFee.requiredFee(summary: summary, rate: freshFeeRate, tangemInputs: activeProfile.isTangemWallet, kip22Inputs: activeProfile.isKip22Wallet),
                  let actualFee = summary.feeSompi else {
                showBuildError("Could not calculate the transaction fee. Try again.")
                return
            }
            guard actualFee >= requiredFee else {
                showBuildError("Fee too low. Required: \(formatKas(sompi: requiredFee)). Update the fee and try again.")
                return
            }

            guard let builtInputs = summary.inputs,
                  builtInputs.count == draft.selectedInputs.count
            else {
                throw SendVerificationError.inputCountMismatch
            }

            let selectedOutpoints = Set(
                draft.selectedInputs.map { $0.outpointKey.lowercased() }
            )

            let builtOutpoints = Set(
                try builtInputs.map { input -> String in
                    guard let txID = input.txID?.lowercased(),
                          let index = input.index
                    else {
                        throw SendVerificationError.missingInputOutpoint
                    }

                    return "\(txID):\(index)"
                }
            )

            guard builtOutpoints == selectedOutpoints else {
                throw SendVerificationError.inputOutpointMismatch
            }

            guard let outputs = summary.outputs,
                  !outputs.isEmpty
            else {
                throw SendVerificationError.missingOutputs
            }

            let verifiedRecipients: [SendDraftRecipient]
            if sendMax, draft.recipients.count == 1,
               let output = outputs.first, outputs.count == 1,
               output.address?.caseInsensitiveCompare(draft.destination) == .orderedSame,
               let amount = output.amountSompi {
                verifiedRecipients = [SendDraftRecipient(address: draft.destination, amountSompi: amount)]
                amountText = formatPlainKas(sompi: amount)
            } else {
                verifiedRecipients = draft.recipients
            }
            for recipient in verifiedRecipients {
                let normalizedAddress = recipient.address.lowercased()
                let matches = outputs.filter {
                    $0.address?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        == normalizedAddress
                        && $0.amountSompi == recipient.amountSompi
                }
                guard matches.count == 1 else {
                    throw SendVerificationError.destinationMismatch
                }
            }
            let verifiedRecipientTotal = verifiedRecipients.reduce(0) {
                $0 + $1.amountSompi
            }

            guard let totalInput = summary.totalInputSompi,
                  let totalOutput = summary.totalOutputSompi,
                  let reportedFee = summary.feeSompi,
                  totalInput >= totalOutput,
                  totalInput - totalOutput == reportedFee
            else {
                throw SendVerificationError.invalidFeeArithmetic
            }

            if selectedFee == .custom,
               reportedFee != transactionFeeSompi {
                throw SendVerificationError.customFeeMismatch
            }

            let afterAmount = totalInput.subtractingReportingOverflow(
                verifiedRecipientTotal
            )
            guard !afterAmount.overflow else {
                throw SendVerificationError.invalidFeeArithmetic
            }

            let afterFee = afterAmount.partialValue.subtractingReportingOverflow(
                reportedFee
            )
            guard !afterFee.overflow else {
                throw SendVerificationError.invalidFeeArithmetic
            }
            let verifiedChangeSompi = afterFee.partialValue

            let verifiedChangeOutputs: [PlannedChangeOutput]
            if requiresExplicitChangePlan {
                verifiedChangeOutputs = plannedChangeOutputs
            } else if verifiedChangeSompi > 0 {
                guard activeProfile.changeAddresses.indices.contains(
                    activeProfile.nextChangeIndex
                ) else {
                    throw SendVerificationError.changeAddressUnavailable
                }
                verifiedChangeOutputs = [
                    PlannedChangeOutput(
                        addressIndex: activeProfile.nextChangeIndex,
                        address: activeProfile.changeAddresses[
                            activeProfile.nextChangeIndex
                        ],
                        amountSompi: verifiedChangeSompi
                    )
                ]
            } else {
                verifiedChangeOutputs = []
            }

            for output in outputs {
                guard let address = output.address?
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                    .lowercased(),
                      let outputAmount = output.amountSompi
                else {
                    throw SendVerificationError.invalidOutput
                }

                let isDestination = verifiedRecipients.contains {
                    $0.address.lowercased() == address
                        && $0.amountSompi == outputAmount
                }

                let isWalletChange = verifiedChangeOutputs.contains {
                    $0.id == address && $0.amountSompi == outputAmount
                }

                guard isDestination || isWalletChange else {
                    throw SendVerificationError.unknownOutput
                }
            }

            guard verifiedChangeSompi == verifiedChangeOutputs.reduce(0, { $0 + $1.amountSompi }),
                  outputs.count == verifiedRecipients.count + verifiedChangeOutputs.count,
                  countedOutputsMatch(outputs, recipients: verifiedRecipients, changeOutputs: verifiedChangeOutputs)
            else { throw SendVerificationError.changeAddressMismatch }

            let normalizedDestination = verifiedRecipients[0].address.lowercased()

            unsignedPSKB = pskb
            if var session = walletStore.sendSession(
                id: sessionID,
                profileID: activeProfile.id
            ) {
                session.destination = normalizedDestination
                session.amountText = amountText
                session.sendMax = sendMax
                session.feeChoice = selectedFee.rawValue
                session.customFeeText = customFeeText
                session.changeOutputs = requiresExplicitChangePlan
                    ? verifiedChangeOutputs
                    : changeOutputs
                session.recipients = verifiedRecipients.map {
                    SendRecipientDraft(
                        address: $0.address,
                        amountText: formatPlainKas(sompi: $0.amountSompi)
                    )
                }
                session.usesManualChangeAllocation = usesManualChangeAllocation
                session.unsignedPSKB = pskb
                session.verifiedDigest = SHA256.hash(
                    data: Data(pskb.utf8)
                ).map { String(format: "%02x", $0) }.joined()
                session.labelDraft = labelDraft
                session.stage = .verified
                walletStore.updateSendSession(session)
            }
            verifiedReview = VerifiedTransactionReview(
                profileID: activeProfile.id,
                transactionType: transactionType,
                destination: normalizedDestination,
                amountSompi: verifiedRecipients[0].amountSompi,
                recipients: verifiedRecipients,
                feeSompi: reportedFee,
                feeRateSompiPerGram: freshFeeRate,
                usesExactFee: selectedFee == .custom,
                changeSompi: verifiedChangeSompi,
                changeOutputs: verifiedChangeOutputs,
                selectedInputCount: builtInputs.count,
                selectedOutpoints: draft.selectedInputs.map { $0.outpointKey },
                unsignedPSKB: pskb,
                verifiedDigest: SHA256.hash(
                    data: Data(pskb.utf8)
                ).map {
                    String(format: "%02x", $0)
                }.joined(),
                selectedInputsVerified: true,
                destinationVerified: true,
                changeVerified: true,
                feeVerified: true,
                labelAssignment: BroadcastLabelAssignment.make(
                    profile: activeProfile, draft: labelDraft,
                    changeOutputs: verifiedChangeOutputs, outputs: outputs
                )
            )
        } catch {
            showBuildError(error.localizedDescription)
        }
    }

    @MainActor
    private func showBuildError(_ message: String) {
        buildErrorMessage = StandardSendFee.errorMessage(message)
        showingBuildError = true
    }

    private func restoreSendSession() {
        guard let session = walletStore.sendSession(
            id: sessionID,
            profileID: profile.id
        ) else { return }
        labelDraft = session.labelDraft
        amountBeforeSendMax = session.amountBeforeSendMax
        destinationAddress = session.destination
        amountText = session.amountText
        if let primaryRecipient = session.recipients.first {
            destinationAddress = primaryRecipient.address
            amountText = primaryRecipient.amountText
        }
        additionalRecipients = Array(session.recipients.dropFirst())
        sendMax = session.sendMax
        selectedFee = SendFeeChoice(rawValue: session.feeChoice) ?? .normal
        customFeeText = session.customFeeText
        changeOutputs = session.changeOutputs
        usesManualChangeAllocation = transactionType == .standard
            ? session.usesManualChangeAllocation
            : true
        if !destinationAddress.isEmpty {
            validateDestinationAddress(destinationAddress)
        }
    }

    private func persistSendSession() {
        guard var session = walletStore.sendSession(
            id: sessionID,
            profileID: profile.id
        ) else { return }
        session.labelDraft = labelDraft
        session.amountBeforeSendMax = amountBeforeSendMax
        session.destination = destinationAddress
        session.amountText = amountText
        if session.recipients.isEmpty {
            session.recipients = [SendRecipientDraft(
                address: destinationAddress,
                amountText: amountText
            )]
        } else {
            session.recipients[0].address = destinationAddress
            session.recipients[0].amountText = amountText
        }
        session.recipients = [session.recipients[0]] + additionalRecipients
        session.sendMax = sendMax
        session.feeChoice = selectedFee.rawValue
        session.customFeeText = customFeeText
        session.changeOutputs = changeOutputs
        session.usesManualChangeAllocation = usesManualChangeAllocation
        walletStore.updateSendSession(session)
    }

    private func cancelTransactionAndReturnToWallet() {
        addressValidationTask?.cancel()
        walletStore.cancelSendSession(id: sessionID, profileID: profile.id)
        coinControlStore.clearSelection()
        unsignedPSKB = nil
        verifiedReview = nil
        destinationAddress = ""
        amountText = ""
        customFeeText = ""
        labelDraft = SendLabelDraft()
        showingSendFlow = false
    }

    private var changeAddressCard: some View {
        Button {
            showingChangeAddressPicker = true
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(changeOutputs.count == 1 ? "Change Address" : "Change Addresses")
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(changeOutputs.isEmpty
                         ? "Select a fresh change address"
                         : changeOutputs.count == 1
                            ? changeOutputs[0].address
                            : "\(changeOutputs.count) selected")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
            }
            .padding()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(sendMax)
    }

    private var decoyFundingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle.fill")
                    .foregroundStyle(accentColor)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Decoy funding estimate")
                        .font(.subheadline.weight(.semibold))
                    Text("One change output matches your payment, so the maximum is about half your selected balance after fees and minimum change amounts.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 8) {
                fundingEstimateRow("Selected inputs", value: selectedTotalSompi.map(formatKas(sompi:)) ?? "—")
                fundingEstimateRow(
                    "Max amount to send",
                    value: decoyMaxAmountSompi.map { "About \(formatKas(sompi: $0))" }
                        ?? (requestedFeeSompi == nil ? "Fee estimate loading" : "Insufficient funds"),
                    valueColor: decoyMaxAmountSompi == nil && requestedFeeSompi != nil ? .red : .primary
                )
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 15, style: .continuous)
                .stroke(Color.primary.opacity(0.045), lineWidth: 1)
        }
    }

    private func fundingEstimateRow(
        _ title: String,
        value: String,
        valueColor: Color = .primary
    ) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .fontWeight(.medium)
                .monospacedDigit()
                .foregroundStyle(valueColor)
        }
        .font(.footnote)
    }

    private func countedOutputsMatch(
        _ outputs: [PSKTSummaryOutput],
        recipients: [SendDraftRecipient],
        changeOutputs: [PlannedChangeOutput]
    ) -> Bool {
        var expected: [String: Int] = [:]
        for recipient in recipients {
            expected["\(recipient.address.lowercased())|\(recipient.amountSompi)", default: 0] += 1
        }
        for output in changeOutputs {
            expected["\(output.id)|\(output.amountSompi)", default: 0] += 1
        }
        var actual: [String: Int] = [:]
        for output in outputs {
            guard let address = output.address?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  let amount = output.amountSompi
            else { return false }
            actual["\(address)|\(amount)", default: 0] += 1
        }
        return actual == expected
    }

    private var destinationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Destination")
                    .font(.headline)

                Spacer()

                if transactionType != .decoy,
                   additionalRecipients.count < 3 {
                    Button {
                        amountEntryUsesUSD = false
                        additionalRecipients.append(SendRecipientDraft())
                    } label: {
                        Image(systemName: "plus")
                            .font(.headline)
                    }
                    .tint(accentColor)
                    .accessibilityLabel("Add destination")
                }

                if isValidatingAddress {
                    ProgressView()
                        .controlSize(.small)
                } else if !destinationAddress.isEmpty {
                    Image(
                        systemName: destinationLooksValid
                            ? "checkmark.circle.fill"
                            : "xmark.circle.fill"
                    )
                    .foregroundStyle(
                        destinationLooksValid ? accentColor : .red
                    )
                }
            }

            TextField(
                "\(preferences.network.addressPrefix)...",
                text: $destinationAddress,
                axis: .vertical
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.system(.subheadline, design: .monospaced))
            .lineLimit(2...4)
            .padding(12)
            .background(
                Color(.tertiarySystemGroupedBackground),
                in: RoundedRectangle(
                    cornerRadius: 12,
                    style: .continuous
                )
            )
            .overlay {
                RoundedRectangle(
                    cornerRadius: 12,
                    style: .continuous
                )
                .stroke(
                    destinationAddress.isEmpty
                        ? Color.primary.opacity(0.06)
                        : destinationLooksValid
                            ? accentColor.opacity(0.75)
                            : Color.red.opacity(0.65),
                    lineWidth: 1
                )
            }
            .onChange(of: destinationAddress) { _, newValue in
                let normalized = normalizedAddress(from: newValue)

                if normalized != destinationAddress {
                    destinationAddress = normalized
                    return
                }

                validateDestinationAddress(normalized)
            }

            HStack(spacing: 10) {
                Button {
                    let pasted = normalizedAddress(
                        from: UIPasteboard.general.string ?? ""
                    )
                    destinationAddress = pasted
                    validateDestinationAddress(pasted)
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                }
                .buttonStyle(.bordered)

                Button {
                    addressScanRequest = SendAddressScanRequest(
                        recipientID: nil
                    )
                } label: {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                }
                .buttonStyle(.bordered)
            }

            if let message = addressValidationMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(
                        isValidatingAddress
                            ? .secondary
                            : destinationLooksValid
                                ? accentColor
                                : .red
                    )
            }

            if !additionalRecipients.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Amount")
                        .font(.headline)
                    Text(availableBalanceText(excludingRecipientID: nil))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                destinationAmountField(text: $amountText)
            }
        }
        .sendStyleCard()
    }

    private func destinationAmountField(text: Binding<String>) -> some View {
        HStack(spacing: 10) {
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .font(.title3.weight(.semibold).monospacedDigit())
            Text(preferences.network.currencySymbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(
            Color(.tertiarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 12)
        )
    }

    private var amountCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Amount")
                    .font(.headline)

                Text(selectedTotalSummaryText)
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
                .disabled(usdSpotPrice == nil)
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
                in: RoundedRectangle(
                    cornerRadius: 12,
                    style: .continuous
                )
            )
            .sensoryFeedback(.selection, trigger: amountEntryUsesUSD)

            Toggle("Send Max", isOn: $sendMax)
                .font(.subheadline.weight(.semibold))
                .tint(accentColor)
                .disabled(
                    selectedTotalSompi == nil
                        || transactionType != .standard
                        || isRefreshingSendMaxFee
                )

            if !amountText.isEmpty && !amountLooksValid {
                Text(
                    "Amount plus fee must fit within the selected input total."
                )
                .font(.caption)
                .foregroundStyle(.red)
            }

            if transactionType != .standard {
                if isResolvingLivePlan {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small)
                        Text("Calculating exact transaction fee…")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if let livePlanError {
                    Text(livePlanError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .sendStyleCard()
    }

    private var amountEntryText: Binding<String> {
        Binding(
            get: {
                amountEntryUsesUSD ? usdAmountText : amountText
            },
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
        guard let price = priceService.price(for: .usd),
              price.isFinite,
              price > 0 else { return nil }
        return price
    }

    private func toggleAmountEntryCurrency() {
        if amountEntryUsesUSD {
            amountEntryUsesUSD = false
            return
        }

        guard usdSpotPrice != nil else { return }
        syncUSDAmountFromKASIfNeeded()
        amountEntryUsesUSD = true
    }

    private func syncUSDAmountFromKASIfNeeded() {
        guard let price = usdSpotPrice else { return }
        guard let sompi = parseKasTextToSompi(amountText) else {
            usdAmountText = ""
            return
        }

        let kas = Double(sompi) / 100_000_000
        usdAmountText = formatUSDInput(kas * price)
    }

    private func updateKASAmountFromUSD(_ text: String) {
        guard let price = usdSpotPrice else { return }
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)


        guard !normalized.isEmpty else {
            amountText = ""
            return
        }

        guard let parsed = KasAmountFormat.parse(normalized),
              case let usd = Double(parsed) / 100_000_000,
              usd.isFinite,
              usd >= 0 else {
            amountText = ""
            return
        }

        let sompi = (usd / price * 100_000_000).rounded()
        guard sompi.isFinite,
              sompi >= 0,
              sompi < Double(UInt64.max) else {
            amountText = ""
            return
        }

        amountText = formatPlainKas(sompi: UInt64(sompi))
    }

    private func formatUSDInput(_ value: Double) -> String {
        value.formatted(
            .number
                .grouping(.never)
                .precision(.fractionLength(0...5))
        )
    }

    private func updateSendMaxAmount() {
        guard sendMax, let maximumSendSompi else { return }
        amountText = formatPlainKas(sompi: maximumSendSompi)
        syncUSDAmountFromKASIfNeeded()
    }

    @MainActor
    private func refreshFeeEstimateForSendMode() async {
        guard !isRefreshingSendMaxFee else { return }
        guard let activeProfile = walletStore.profiles.first(
            where: { $0.id == profile.id }
        ) else {
            return
        }

        isRefreshingSendMaxFee = true
        defer { isRefreshingSendMaxFee = false }

        await syncService.refresh(
            .init(reason: .feeEstimate),
            profile: activeProfile,
            walletStore: walletStore,
            engine: engine,
            preferences: preferences
        )
        updateSendMaxAmount()
    }

    private var feeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Fee")
                .font(.headline)

            Picker("Fee", selection: $selectedFee) {
                ForEach(SendFeeChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .pickerStyle(.segmented)

            if selectedFee == .custom {
                HStack(spacing: 10) {
                    TextField("0", text: $customFeeText)
                        .keyboardType(.decimalPad)
                        .focused($customFeeFieldFocused)
                        .font(
                            .subheadline
                                .weight(.semibold)
                                .monospacedDigit()
                        )

                    Text(preferences.network.currencySymbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .id("custom-fee-field")
                .padding(12)
                .background(
                    Color(.tertiarySystemGroupedBackground),
                    in: RoundedRectangle(
                        cornerRadius: 12,
                        style: .continuous
                    )
                )
            } else {
                EmptyView()
            }
        }
        .sendStyleCard()
    }

    private var canChooseChangeLabel: Bool {
        guard !sendMax, livePlanError == nil else { return false }
        if addressValidation != nil, !isValidatingAddress, !destinationLooksValid { return false }
        if selectedFee == .custom,
           !customFeeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           !feeLooksValid { return false }
        if let selectedTotalSompi, let totalRecipientSompi, let requestedFeeSompi {
            let required = totalRecipientSompi.addingReportingOverflow(requestedFeeSompi)
            if required.overflow || required.partialValue > selectedTotalSompi { return false }
        }
        // Missing inputs and an unfinished change plan are normal while editing.
        return true
    }

    private var labelChangeOutputCount: Int {
        guard !sendMax else { return 0 }
        if requiresLiveChangePlan {
            guard !isResolvingLivePlan, livePlanError == nil, resolvedChangeFeeSompi != nil else { return 0 }
            return changeOutputs.filter { $0.amountSompi > 0 }.count
        }
        guard let availableChangeSompi, availableChangeSompi > 0 else { return 0 }
        return max(1, changeOutputs.count)
    }

    private var labelCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Label")
                .font(.headline)

            TextField("Optional label", text: $labelDraft.text, axis: .vertical)
                .font(.subheadline)
                .lineLimit(1...3)
                .padding(12)
                .background(
                    Color(.tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.06), lineWidth: 1)
                }
                .accessibilityLabel("Optional transaction label")

            VStack(spacing: 0) {
                labelCheckbox(
                    "Include label in transaction card",
                    isChecked: $labelDraft.includeInTransactionCard
                )
                labelCheckbox(
                    labelChangeOutputCount > 1
                        ? "Include label in change UTXO cards"
                        : "Include label in change UTXO card",
                    isChecked: Binding(
                        get: { canChooseChangeLabel && labelDraft.includeInChangeUTXOCards },
                        set: { labelDraft.includeInChangeUTXOCards = $0 }
                    ),
                    isEnabled: canChooseChangeLabel
                )
            }
        }
        .sendStyleCard()
    }

    private func labelCheckbox(_ title: String, isChecked: Binding<Bool>, isEnabled: Bool = true) -> some View {
        Button {
            isChecked.wrappedValue.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: isChecked.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: 21, weight: .regular))
                    .foregroundStyle(isChecked.wrappedValue ? accentColor : Color.secondary)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 0)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .accessibilityLabel(title)
        .accessibilityValue(isEnabled ? (isChecked.wrappedValue ? "Checked" : "Unchecked") : "Unavailable")
        .accessibilityAddTraits(isChecked.wrappedValue ? .isSelected : [])
    }

    private func validateDestinationAddress(_ address: String) {
        addressValidationTask?.cancel()
        addressValidation = nil

        let trimmed = address
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

        guard !trimmed.isEmpty else {
            isValidatingAddress = false
            return
        }

        isValidatingAddress = true

        addressValidationTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }

            do {
                let result = try await engine.validateAddress(trimmed)
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    addressValidation = result
                    isValidatingAddress = false

                    if result.valid && result.network == preferences.network.rawValue,
                       let normalized = result.normalized,
                       normalized != destinationAddress {
                        destinationAddress = normalized
                    }
                    if result.valid && result.network == preferences.network.rawValue {
                        scheduleLivePlanResolution()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    addressValidation = AddressValidationResult(
                        valid: false,
                        network: nil,
                        normalized: nil,
                        reason: error.localizedDescription
                    )
                    isValidatingAddress = false
                }
            }
        }
    }

    private func normalizedAddress(from rawValue: String) -> String {
        rawValue
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            .replacingOccurrences(
                of: "kaspa://",
                with: "kaspa:",
                options: [.caseInsensitive]
            )
    }

    private func parseKasTextToSompi(_ text: String) -> UInt64? {
        KasAmountFormat.parse(text)
    }

    private var selectedTotalSummaryText: String {
        guard let selectedTotalSompi else {
            return "Available balance: Invalid"
        }
        if amountEntryUsesUSD,
           let price = usdSpotPrice {
            let kas = Double(selectedTotalSompi) / 100_000_000
            let usdText = (kas * price).formatted(
                .currency(code: "USD")
                    .precision(.fractionLength(2))
            )
            return "Available balance: \(usdText)"
        }
        return "Available balance: \(formatKas(sompi: selectedTotalSompi))"
    }

    private func formatKas(sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func formatFeeRate(_ rate: Double) -> String {
        rate.formatted(
            .number
                .precision(.fractionLength(0...3))
                .grouping(.never)
        )
    }

    private func formatPlainKas(sompi: UInt64) -> String {
        KasAmountFormat.input(sompi)
    }
}

private struct AdditionalRecipientCard: View {
    @Binding var recipient: SendRecipientDraft
    let onRemove: () -> Void
    let onScan: () -> Void
    let availableBalanceText: String?
    let amountWarning: String?
    let isResolvingLivePlan: Bool
    let livePlanError: String?
    let onValidationChange: (Bool) -> Void

    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @State private var validation: AddressValidationResult?
    @State private var isValidating = false
    @State private var validationTask: Task<Void, Never>?

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Additional Destination")
                    .font(.headline)
                Spacer()
                if isValidating {
                    ProgressView().controlSize(.small)
                } else if !recipient.address.isEmpty {
                    Image(systemName: validation?.valid == true && validation?.network == preferences.network.rawValue
                        ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(validation?.valid == true && validation?.network == preferences.network.rawValue
                            ? accentColor : .red)
                }
                Button(role: .destructive, action: onRemove) {
                    Image(systemName: "minus.circle.fill")
                }
                .accessibilityLabel("Remove destination")
            }

            TextField("\(preferences.network.addressPrefix)...", text: $recipient.address, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(.subheadline, design: .monospaced))
                .lineLimit(2...4)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(
                            recipient.address.isEmpty
                                ? Color.primary.opacity(0.06)
                                : validation?.valid == true
                                    ? accentColor.opacity(0.75)
                                    : Color.red.opacity(0.65),
                            lineWidth: 1
                        )
                }

            HStack(spacing: 10) {
                Button {
                    recipient.address = normalizedAddress(
                        from: UIPasteboard.general.string ?? ""
                    )
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                }
                .buttonStyle(.bordered)

                Button(action: onScan) {
                    Label("Scan QR", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .frame(height: 22)
                }
                .buttonStyle(.bordered)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Amount")
                    .font(.headline)
                if let availableBalanceText {
                    Text(availableBalanceText)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }

            HStack(spacing: 10) {
                TextField("0", text: $recipient.amountText)
                    .keyboardType(.decimalPad)
                    .font(.title3.weight(.semibold).monospacedDigit())
                Text(preferences.network.currencySymbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

            if let amountWarning {
                Text(amountWarning)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if isResolvingLivePlan {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text("Calculating exact transaction fee…")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if let livePlanError {
                Text(livePlanError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let validation, !recipient.address.isEmpty {
                Text(validation.valid && validation.network == preferences.network.rawValue
                    ? "Valid \(preferences.network.title) address."
                    : (validation.reason ?? "Address must be on \(preferences.network.title)."))
                    .font(.caption)
                    .foregroundStyle(validation.valid && validation.network == preferences.network.rawValue
                        ? accentColor : .red)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 15))
        .onChange(of: recipient.address) { _, address in
            let normalized = normalizedAddress(from: address)
            if normalized != address {
                recipient.address = normalized
                return
            }
            validate(normalized)
        }
        .task { validate(recipient.address) }
        .onDisappear { validationTask?.cancel() }
    }

    private func validate(_ address: String) {
        validationTask?.cancel()
        validation = nil
        onValidationChange(false)
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            isValidating = false
            return
        }
        isValidating = true
        validationTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                let result = try await engine.validateAddress(trimmed)
                guard !Task.isCancelled,
                      trimmed == recipient.address.trimmingCharacters(in: .whitespacesAndNewlines)
                else { return }
                await MainActor.run {
                    validation = result
                    isValidating = false
                    onValidationChange(result.valid && result.network == preferences.network.rawValue)
                    if result.valid && result.network == preferences.network.rawValue,
                       let normalized = result.normalized {
                        recipient.address = normalized
                    }
                }
            } catch {
                guard !Task.isCancelled,
                      trimmed == recipient.address.trimmingCharacters(in: .whitespacesAndNewlines)
                else { return }
                await MainActor.run {
                    validation = AddressValidationResult(valid: false, network: nil, normalized: nil, reason: error.localizedDescription)
                    isValidating = false
                    onValidationChange(false)
                }
            }
        }
    }

    private func normalizedAddress(from rawValue: String) -> String {
        rawValue
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(
                of: "kaspa://",
                with: "kaspa:",
                options: [.caseInsensitive]
            )
    }
}

struct BroadcastTransactionLabel: View {
    var isBusy = false
    var title = "Broadcast Transaction"

    var body: some View {
        HStack(spacing: 8) {
            if isBusy { ProgressView().controlSize(.small) }
            Text(title).font(.headline)
        }
        .frame(maxWidth: .infinity)
    }
}

struct VerifiedTransactionReview: Identifiable, Hashable {
    let id = UUID()
    let profileID: UUID
    let transactionType: SendTransactionType
    let destination: String
    let amountSompi: UInt64
    let recipients: [SendDraftRecipient]
    let feeSompi: UInt64
    let feeRateSompiPerGram: Double
    let usesExactFee: Bool
    let changeSompi: UInt64
    let changeOutputs: [PlannedChangeOutput]
    let selectedInputCount: Int
    let selectedOutpoints: [String]
    let unsignedPSKB: String
    let verifiedDigest: String
    let selectedInputsVerified: Bool
    let destinationVerified: Bool
    let changeVerified: Bool
    let feeVerified: Bool
    var labelAssignment: BroadcastLabelAssignment? = nil

    var recipientTotalSompi: UInt64 {
        recipients.reduce(0) { $0 &+ $1.amountSompi }
    }

    static func == (
        lhs: VerifiedTransactionReview,
        rhs: VerifiedTransactionReview
    ) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension VerifiedTransactionReview {
    init(
        profileID: UUID,
        destination: String,
        amountSompi: UInt64,
        feeSompi: UInt64,
        changeSompi: UInt64,
        selectedInputCount: Int,
        selectedOutpoints: [String],
        unsignedPSKB: String,
        verifiedDigest: String,
        selectedInputsVerified: Bool,
        destinationVerified: Bool,
        changeVerified: Bool,
        feeVerified: Bool,
        changeOutputs: [PlannedChangeOutput] = []
    ) {
        self.profileID = profileID
        transactionType = .standard
        self.destination = destination
        self.amountSompi = amountSompi
        recipients = [SendDraftRecipient(address: destination, amountSompi: amountSompi)]
        self.feeSompi = feeSompi
        feeRateSompiPerGram = 0
        usesExactFee = true
        self.changeSompi = changeSompi
        self.changeOutputs = changeOutputs
        self.selectedInputCount = selectedInputCount
        self.selectedOutpoints = selectedOutpoints
        self.unsignedPSKB = unsignedPSKB
        self.verifiedDigest = verifiedDigest
        self.selectedInputsVerified = selectedInputsVerified
        self.destinationVerified = destinationVerified
        self.changeVerified = changeVerified
        self.feeVerified = feeVerified
    }

}

/// Authentication may suspend while the selected account or node changes.
/// Bind authorization to the reviewed context before invoking network submission.
@MainActor
enum TransactionBroadcastAuthorization {
    static func run(verifyContext: () throws -> Void, authorize: () async -> Bool,
                    broadcast: () async throws -> String) async throws -> String? {
        try verifyContext()
        let authorized = await authorize()
        try Task.checkCancellation()
        try verifyContext()
        guard authorized else { return nil }
        return try await broadcast()
    }
}

private struct VerifiedTransactionReviewView: View {
    let review: VerifiedTransactionReview
    var onTestnetBroadcast: ((String) -> Void)? = nil
    let onComplete: () -> Void
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var appLockService: AppLockService

    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore

    @State private var signingSessionID = UUID()
    @State private var showingSigning = false
    @State private var isCheckingReviewFee = false
    @State private var reviewFeeErrorMessage: String?
    @State private var isBroadcastingTestnet = false
    @State private var isScanningTangemCard = false
    @State private var pendingTangemSubmission: TangemSubmissionCheckpoint?
    @State private var confirmingTangemRetry = false
    @State private var testnetErrorMessage: String?
    @State private var testnetTransactionID: String?
    @State private var showingBroadcastSuccess = false
    @State private var finishSendFlowAfterSuccessDismissal = false

    private let accentColor = Color(
        red: 0.20,
        green: 0.62,
        blue: 0.57
    )

    private var usesTangemSigning: Bool {
        walletStore.profiles.first(where: { $0.id == review.profileID })?.isTangemWallet == true
    }

    private var usesLocalTestnetSigning: Bool {
        preferences.network == .testnet10 && walletStore.profiles.first(where: { $0.id == review.profileID })?.isLocalTestnetWallet == true
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                VerifiedTransactionSummaryCards(
                    review: review
                )
                securityChecksCard
                if preferences.network == .testnet10 || usesTangemSigning, let testnetErrorMessage {
                    Text(testnetErrorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if usesTangemSigning, let checkpoint = pendingTangemSubmission {
                    HStack {
                        Button("Check Submission") { Task { await recoverTangemSubmission(checkpoint, retry: false) } }
                        Spacer()
                        Button("Retry Submission") { confirmingTangemRetry = true }
                    }
                    .buttonStyle(.bordered)
                    .disabled(isBroadcastingTestnet)
                }
                if !usesLocalTestnetSigning && !usesTangemSigning {
                    continueButton
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Review Transaction")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .onDisappear {
            if !isScanningTangemCard { signingSessionID = UUID() }
        }
        .navigationBarBackButtonHidden(usesTangemSigning && isBroadcastingTestnet)
        .task(id: review.id) {
            guard usesTangemSigning, let profile = walletStore.profiles.first(where: { $0.id == review.profileID }) else { return }
            do {
                if let checkpoint = try TangemSubmissionStore.pending(profile: profile, outpoints: review.selectedOutpoints) {
                    pendingTangemSubmission = checkpoint
                    testnetTransactionID = checkpoint.transactionID
                    testnetErrorMessage = "Previous submission status is uncertain. Transaction: " + checkpoint.transactionID
                }
            } catch { testnetErrorMessage = error.localizedDescription }
        }
        .confirmationDialog("Retry Previous Submission?", isPresented: $confirmingTangemRetry, titleVisibility: .visible) {
            if let checkpoint = pendingTangemSubmission {
                Button("Retry Submission") { Task { await recoverTangemSubmission(checkpoint, retry: true) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let checkpoint = pendingTangemSubmission {
                let recipients = checkpoint.recipients.isEmpty
                    ? "To: \(checkpoint.destination)\nAmount: \(formatKas(checkpoint.amount))"
                    : checkpoint.recipients.map { "\($0.address)\n\(formatKas($0.amount))" }.joined(separator: "\n\n")
                Text(recipients + "\nFee: \(formatKas(checkpoint.fee))")
            }
        }
        .toolbar {
            if preferences.network == .testnet10 {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("Testnet 10").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if usesTangemSigning {
                tangemBroadcastButton
            } else if usesLocalTestnetSigning {
                testnetBroadcastButton
            }
        }
        .navigationDestination(isPresented: $showingSigning) {
            VerifiedSigningPreparationView(
                review: review,
                onComplete: {
                    showingSigning = false
                    onComplete()
                }
            )
        }
        .fullScreenCover(
            isPresented: $showingBroadcastSuccess,
            onDismiss: {
                guard finishSendFlowAfterSuccessDismissal else { return }
                finishSendFlowAfterSuccessDismissal = false
                onComplete()
            }
        ) {
            if let testnetTransactionID {
                BroadcastSuccessView(transactionID: testnetTransactionID) {
                    finishSendFlowAfterSuccessDismissal = true
                    showingBroadcastSuccess = false
                }
            }
        }
    }







    private var securityChecksCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Security Checks")
                .font(.title3.weight(.semibold))

            securityRow(
                "Selected inputs match the decoded PSKB",
                passed: review.selectedInputsVerified
            )

            securityRow(
                "All destinations and amounts match",
                passed: review.destinationVerified
            )

            securityRow(
                "All change outputs belong to this wallet",
                passed: review.changeVerified
            )

            securityRow(
                "Fee matches decoded input and output totals",
                passed: review.feeVerified
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
    }

    private var continueButton: some View {
        VStack(spacing: 10) {
            if let reviewFeeErrorMessage {
                Text(reviewFeeErrorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                Task {
                    guard !isCheckingReviewFee else { return }
                    isCheckingReviewFee = true
                    defer { isCheckingReviewFee = false }
                    reviewFeeErrorMessage = await refreshedFeeError()
                    guard reviewFeeErrorMessage == nil else { return }

                    let currentDigest = SHA256.hash(
                        data: Data(review.unsignedPSKB.utf8)
                    ).map { String(format: "%02x", $0) }.joined()
                    guard currentDigest == review.verifiedDigest else {
                        assertionFailure("Verified PSKB integrity failure.")
                        return
                    }
                    showingSigning = true
                }
            } label: {
                Group {
                    if isCheckingReviewFee {
                        ProgressView()
                    } else {
                        Text("Sign Transaction")
                    }
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(
                isCheckingReviewFee || !review.selectedInputsVerified
                    || !review.destinationVerified
                    || !review.changeVerified
                    || !review.feeVerified
            )
        }
    }

    private func refreshedFeeError(nodeConfiguration: [String: Any]? = nil, network: KaspaNetwork? = nil) async -> String? {
        let node = nodeConfiguration ?? preferences.nodeConfiguration
        let selectedNetwork = network ?? preferences.network
        do {
            let estimate = try await engine.getFeeEstimate(
                nodeConfiguration: node
            )
            let summary = try await engine.summarizePSKB(review.unsignedPSKB, network: selectedNetwork)
            guard let requiredFee = StandardSendFee.requiredFee(summary: summary,
                    rate: review.usesExactFee ? 0 : estimate.normalSompiPerGram,
                    kip22Inputs: walletStore.profiles.first(where: { $0.id == review.profileID })?.isKip22Wallet == true) else {
                return "Could not verify the transaction fee. Go back and try again."
            }
            if review.feeSompi < requiredFee {
                return "Fee too low. Required: \(requiredFee) sompi. Go back to update the transaction."
            }
            return nil
        } catch {
            return "Could not update the network fee. Try again."
        }
    }

    private var tangemBroadcastButton: some View {
        Button {
            Task { await signAndBroadcastTangem() }
        } label: {
            Group {
                if isBroadcastingTestnet { ProgressView() }
                else { Text("Sign & Broadcast with Tangem").font(.headline) }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isBroadcastingTestnet || testnetTransactionID != nil
            || !review.selectedInputsVerified || !review.destinationVerified || !review.changeVerified || !review.feeVerified)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private func refreshedTangemFeeError(node: [String: Any]) async -> String? {
        do {
            guard let network = KaspaNetwork(rawValue: node["network"] as? String ?? "") else { return "Unsupported Tangem network." }
            let estimate = try await engine.getFeeEstimate(nodeConfiguration: node)
            let summary = try await engine.summarizePSKB(review.unsignedPSKB, network: network)
            guard let fee = StandardSendFee.requiredFee(summary: summary,
                rate: review.usesExactFee ? 0 : estimate.normalSompiPerGram, tangemInputs: true) else {
                return "Could not verify the transaction fee. Go back and try again."
            }
            return review.feeSompi < fee ? "Fee too low. Required: \(fee) sompi. Go back to update the transaction." : nil
        } catch { return "Could not update the network fee. Try again." }
    }

    private var testnetBroadcastButton: some View {
        VStack(spacing: 10) {
            Button {
                Task { await signAndBroadcastTestnet() }
            } label: {
                BroadcastTransactionLabel(isBusy: isBroadcastingTestnet)
                    .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isBroadcastingTestnet || testnetTransactionID != nil
                || !review.selectedInputsVerified || !review.destinationVerified
                || !review.changeVerified || !review.feeVerified)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private func securityRow(
        _ title: String,
        passed: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(
                systemName: passed
                    ? "checkmark.circle.fill"
                    : "xmark.circle.fill"
            )
            .foregroundStyle(passed ? accentColor : .red)

            Text(title)
                .font(.subheadline)
        }
    }

    private func valueRow(
        _ title: String,
        value: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)

            Spacer()

            Text(value)
                .font(.body.weight(.semibold).monospacedDigit())
                .multilineTextAlignment(.trailing)
        }
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    @MainActor
    private func recoverTangemSubmission(_ checkpoint: TangemSubmissionCheckpoint, retry: Bool) async {
        guard !isBroadcastingTestnet, let profile = walletStore.profiles.first(where: { $0.id == review.profileID }),
              profile.isTangemWallet else { return }
        isBroadcastingTestnet = true
        testnetErrorMessage = nil
        defer { isBroadcastingTestnet = false }
        let node = preferences.nodeConfiguration
        let sessionID = signingSessionID
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: node)
        func verifyContext() throws {
            try CovenantNetworkPolicy.requireCurrentReview(context,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: profile.id, selectedAccountID: walletStore.selectedProfileID)
            guard signingSessionID == sessionID, walletStore.selectedProfileID == profile.id,
                  checkpoint.network == preferences.network.rawValue, checkpoint.network == profile.network,
                  checkpoint.accountIdentity == profile.stableIdentity,
                  walletStore.profiles.contains(where: { $0.id == profile.id && $0.kpub == profile.kpub && $0.tangem == profile.tangem }),
                  node["network"] as? String == preferences.network.rawValue else {
                throw SendVerificationError.walletStateChanged
            }
        }
        do {
            try verifyContext()
            let plan = try JSONDecoder().decode(TangemNormalSendPlan.self, from: Data(checkpoint.planJSON.utf8))
            try plan.validate(profile: profile, wire: plan.wire)
            guard plan.transaction_id == checkpoint.transactionID, plan.fee == checkpoint.fee else { throw SendVerificationError.integrityCheckFailed }
            let signaturesJSON = String(decoding: try JSONEncoder().encode(checkpoint.signatures), as: UTF8.self)
            let accepted: Bool
            do {
                accepted = try await engine.tangemSendCall("status", arguments: ["plan": checkpoint.planJSON, "anchor": checkpoint.anchor, "node": node]) as? Bool == true
            } catch {
                // An explicit exact-transaction retry can still use fresh input/network
                // checks if the old status anchor is no longer available on this node.
                guard retry else { throw error }
                accepted = false
            }
            try verifyContext()
            if !accepted {
                guard retry else {
                    testnetErrorMessage = "Not confirmed yet. Transaction: " + checkpoint.transactionID
                    return
                }
                guard let id = try await TransactionBroadcastAuthorization.run(verifyContext: verifyContext,
                    authorize: { await appLockService.authorizeTransactionBroadcast() },
                    broadcast: {
                        guard let id = try await engine.tangemSendCall("broadcast", arguments: ["plan": checkpoint.planJSON, "signatures": signaturesJSON, "node": node]) as? String,
                              id == checkpoint.transactionID else { throw SendVerificationError.integrityCheckFailed }
                        return id
                    }), id == checkpoint.transactionID else { return }
            }
            try verifyContext()
            testnetTransactionID = checkpoint.transactionID
            guard walletStore.recordBroadcastedTransaction(profileID: profile.id, transactionID: checkpoint.transactionID,
                destination: checkpoint.destination, amountSompi: checkpoint.amount, feeSompi: checkpoint.fee,
                committedChangeIndices: checkpoint.changeIndices) else {
                testnetErrorMessage = "Transaction submitted, but local state could not be saved. Refresh before sending again."
                return
            }
            try TangemSubmissionStore.acknowledge(checkpoint)
            pendingTangemSubmission = nil
            showingBroadcastSuccess = true
            await syncService.refresh(.init(reason: .postBroadcast, work: [.wallet]),
                profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
        } catch { testnetErrorMessage = "Check transaction \(checkpoint.transactionID). " + error.localizedDescription }
    }

    @MainActor
    private func signAndBroadcastTangem() async {
        guard !isBroadcastingTestnet, testnetTransactionID == nil,
              let profile = walletStore.profiles.first(where: {
                  $0.id == review.profileID && $0.network == preferences.network.rawValue && $0.isTangemWallet
              }) else { return }
        let network = preferences.network
        isBroadcastingTestnet = true
        testnetErrorMessage = nil
        defer { isBroadcastingTestnet = false }
        let sessionID = signingSessionID
        let node = preferences.nodeConfiguration
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: node)
        func verifyContext() throws {
            guard signingSessionID == sessionID else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
            try CovenantNetworkPolicy.requireCurrentReview(context,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
            guard walletStore.profiles.contains(where: { $0.id == profile.id && $0.kpub == profile.kpub && $0.isTangemWallet && $0.tangem == profile.tangem }) else {
                throw SendVerificationError.walletStateChanged
            }
        }
        do {
            try verifyContext()
            if let checkpoint = try TangemSubmissionStore.pending(profile: profile, outpoints: review.selectedOutpoints) {
                pendingTangemSubmission = checkpoint
                testnetTransactionID = checkpoint.transactionID
                testnetErrorMessage = "Previous submission status is uncertain. Transaction: " + checkpoint.transactionID
                return
            }
            let feeError = await refreshedTangemFeeError(node: node)
            try verifyContext()
            if let feeError { testnetErrorMessage = feeError; return }
            let digest = SHA256.hash(data: Data(review.unsignedPSKB.utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard digest == review.verifiedDigest,
                  review.selectedInputsVerified, review.destinationVerified,
                  review.changeVerified, review.feeVerified else {
                throw SendVerificationError.integrityCheckFailed
            }
            // The Tangem plan checks the selected live inputs directly. A whole-wallet
            // discovery pass here repeats that work and can block on unrelated history.
            let unsigned = try await engine.summarizePSKB(review.unsignedPSKB, network: network)
            try verifyContext()
            let prepared = try await engine.prepareTangemSend(review.unsignedPSKB, profile: profile, node: node)
            try verifyContext()
            guard prepared.plan.fee == review.feeSompi,
                  Set(prepared.plan.inputs.map { $0.id.lowercased() }) == Set(review.selectedOutpoints.map { $0.lowercased() }) else {
                throw SendVerificationError.integrityCheckFailed
            }
            isScanningTangemCard = true
            let signatures: [String]
            do {
                signatures = try await TangemAccountSetup.sign(plan: prepared.plan, profile: profile, wire: review.unsignedPSKB)
                isScanningTangemCard = false
            } catch {
                isScanningTangemCard = false
                throw error
            }
            try verifyContext()
            let signaturesJSON = String(decoding: try JSONEncoder().encode(signatures), as: UTF8.self)
            guard try await engine.tangemSendCall("verify", arguments: ["plan": prepared.json, "signatures": signaturesJSON]) as? Bool == true else {
                throw TangemProofError.message("Tangem signature verification failed.")
            }
            try verifyContext()
            if let feeError = await refreshedTangemFeeError(node: node) { testnetErrorMessage = feeError; return }
            try verifyContext()
            let signedSummary = unsigned
            guard let txid = try await TransactionBroadcastAuthorization.run(verifyContext: verifyContext,
                // The fresh card session and verified signatures above authorize this exact review.
                // Saved-transaction retries retain their separate app authentication.
                authorize: { true },
                broadcast: {
                    let checkpoint = TangemSubmissionCheckpoint(accountIdentity: profile.stableIdentity, network: profile.network,
                        transactionID: prepared.plan.transaction_id, planJSON: prepared.json, signatures: signatures,
                        anchor: prepared.anchor, outpoints: review.selectedOutpoints, destination: review.destination,
                        amount: review.recipientTotalSompi, fee: review.feeSompi, changeIndices: review.changeOutputs.map(\.addressIndex),
                        recipients: review.recipients.map { .init(address: $0.address, amount: $0.amountSompi) })
                    try TangemSubmissionStore.save(checkpoint)
                    pendingTangemSubmission = checkpoint
                    testnetTransactionID = prepared.plan.transaction_id
                    guard let id = try await engine.tangemSendCall("broadcast", arguments: ["plan": prepared.json, "signatures": signaturesJSON, "node": node]) as? String,
                          id == prepared.plan.transaction_id else { throw TangemProofError.message("Unexpected transaction ID.") }
                    return id
                }) else {
                testnetErrorMessage = appLockService.authenticationError.map {
                    "Authentication failed: \($0)"
                } ?? "Authentication is required to broadcast this transaction."
                return
            }
            testnetTransactionID = txid
            let labelsForBroadcast = review.labelAssignment.flatMap {
                BroadcastLabelAssignment.make(profile: $0.profile, draft: $0.draft,
                                              changeOutputs: $0.changeOutputs, outputs: signedSummary.outputs ?? [])
            }
            coinControlStore.saveBroadcastLabels(labelsForBroadcast, transactionID: txid)
            let recorded = walletStore.recordBroadcastedTransaction(
                profileID: review.profileID, transactionID: txid,
                destination: review.recipients.count == 1
                    ? review.destination : "\(review.recipients.count) Destinations",
                amountSompi: review.recipientTotalSompi, feeSompi: review.feeSompi,
                committedChangeIndices: review.changeOutputs.map(\.addressIndex)
            )
            guard recorded else {
                testnetErrorMessage = "Broadcast succeeded, but the local change-address state was not saved. Refresh before sending again."
                return
            }
            if let checkpoint = pendingTangemSubmission {
                try TangemSubmissionStore.acknowledge(checkpoint)
                pendingTangemSubmission = nil
            }
            if let onTestnetBroadcast {
                onTestnetBroadcast(txid)
            } else {
                showingBroadcastSuccess = true
            }
            if context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration), walletStore.selectedProfileID == profile.id {
                await syncService.refresh(.init(reason: .postBroadcast, work: [.wallet]),
                    profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
            }
        } catch {
            if let id = testnetTransactionID {
                testnetErrorMessage = "Submission failed or is uncertain. Check transaction \(id) before retrying. " + error.localizedDescription
                return
            }
            testnetErrorMessage = error is ExternalVaultDiscoveryError
                ? "The account or network changed. Go back and review this transaction again."
                : StandardSendFee.errorMessage(error.localizedDescription)
        }
    }
    @MainActor
    private func signAndBroadcastTestnet() async {
        guard !isBroadcastingTestnet, testnetTransactionID == nil, preferences.network == .testnet10,
              let profile = walletStore.profiles.first(where: {
                  $0.id == review.profileID && $0.network == KaspaNetwork.testnet10.rawValue
              }) else { return }
        isBroadcastingTestnet = true
        testnetErrorMessage = nil
        defer { isBroadcastingTestnet = false }
        let sessionID = signingSessionID
        let node = preferences.nodeConfiguration
        let context = VaultRefreshCoordinator.Context(network: preferences.network.rawValue, node: node)
        func verifyContext() throws {
            guard signingSessionID == sessionID else { throw ExternalVaultDiscoveryError.changedDuringRefresh }
            try CovenantNetworkPolicy.requireCurrentReview(context,
                current: .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration),
                accountID: review.profileID, selectedAccountID: walletStore.selectedProfileID)
            guard walletStore.profiles.contains(where: { $0.id == profile.id && $0.kpub == profile.kpub && $0.isLocalTestnetWallet && $0.addressFormat == profile.addressFormat }) else {
                throw SendVerificationError.walletStateChanged
            }
        }
        do {
            try verifyContext()
            let feeError = await refreshedFeeError(nodeConfiguration: node, network: .testnet10)
            try verifyContext()
            if let feeError { testnetErrorMessage = feeError; return }
            let digest = SHA256.hash(data: Data(review.unsignedPSKB.utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard digest == review.verifiedDigest,
                  review.selectedInputsVerified, review.destinationVerified,
                  review.changeVerified, review.feeVerified else {
                throw SendVerificationError.integrityCheckFailed
            }
            await syncService.refresh(.init(reason: .transactionValidation, work: [.wallet]),
                profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
            try verifyContext()
            guard syncService.state == .connected else {
                throw SendVerificationError.walletStateChanged
            }
            let current = Set((syncService.snapshot?.utxos ?? []).map { $0.id.lowercased() })
            guard review.selectedOutpoints.allSatisfy({ current.contains($0.lowercased()) }) else {
                throw SendVerificationError.walletStateChanged
            }
            let unsigned = try await engine.summarizePSKB(review.unsignedPSKB, network: .testnet10)
            try verifyContext()
            let mnemonic = try TestnetSeedStore.load(for: profile.id)
            let signed = try await (profile.isKip22Wallet
                ? engine.signKip22PSKB(review.unsignedPSKB, mnemonic: mnemonic)
                : engine.signTestnet10FundingPSKB(review.unsignedPSKB, mnemonic: mnemonic))
            try verifyContext()
            let signedSummary = try await engine.summarizePSKB(signed, network: .testnet10)
            try SignedProtectedVaultFundingVerifier.verify(unsigned: unsigned, signed: signedSummary)
            try await engine.verifyStandardPSKBSignatures(signed)
            if profile.isKip22Wallet { try await engine.finalizeKip22PSKB(signed) }
            else { _ = try await engine.finalizeSignedPSKB(signed) }
            try verifyContext()
            guard let txid = try await TransactionBroadcastAuthorization.run(verifyContext: verifyContext,
                authorize: { await appLockService.authorizeTransactionBroadcast() },
                broadcast: {
                    if profile.isKip22Wallet { return try await engine.broadcastKip22PSKB(signed, nodeConfiguration: node) }
                    return try await engine.broadcastSignedPSKB(signed, nodeConfiguration: node)
                }) else {
                testnetErrorMessage = appLockService.authenticationError.map {
                    "Authentication failed: \($0)"
                } ?? "Authentication is required to broadcast this transaction."
                return
            }
            testnetTransactionID = txid
            let labelsForBroadcast = review.labelAssignment.flatMap {
                BroadcastLabelAssignment.make(profile: $0.profile, draft: $0.draft,
                                              changeOutputs: $0.changeOutputs, outputs: signedSummary.outputs ?? [])
            }
            coinControlStore.saveBroadcastLabels(labelsForBroadcast, transactionID: txid)
            let recorded = walletStore.recordBroadcastedTransaction(
                profileID: review.profileID, transactionID: txid,
                destination: review.recipients.count == 1
                    ? review.destination : "\(review.recipients.count) Destinations",
                amountSompi: review.recipientTotalSompi, feeSompi: review.feeSompi,
                committedChangeIndices: review.changeOutputs.map(\.addressIndex)
            )
            guard recorded else {
                testnetErrorMessage = "Broadcast succeeded, but the local change-address state was not saved. Refresh before sending again."
                return
            }
            if let onTestnetBroadcast {
                onTestnetBroadcast(txid)
            } else {
                showingBroadcastSuccess = true
            }
            if context == .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration), walletStore.selectedProfileID == profile.id {
            await syncService.refresh(.init(reason: .postBroadcast, work: [.wallet]),
                profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
            }
        } catch {
            testnetErrorMessage = error is ExternalVaultDiscoveryError
                ? "The account or network changed. Go back and review this transaction again."
                : StandardSendFee.errorMessage(error.localizedDescription)
        }
    }
}

/// Shared surfaces match the existing time-lock Vault Status cards.
struct AppCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }
}

struct AppAddressBubble: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(12)
            .background(Color(.tertiarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.primary.opacity(0.07), lineWidth: 1)
            }
    }
}

struct SendReviewAddressCard: View {
    let title: String
    let address: String
    let accessibilityLabel: String
    var amountText: String? = nil
    var usdText: String? = nil

    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Text(title).font(.title3.weight(.semibold))
                Spacer()
                if let amountText {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(amountText)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        if let usdText {
                            Text(usdText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.trailing)
                }
            }
            Button {
                PrivatePasteboard.copy(address)
                copyFeedbackCenter.showCopied(address)
            } label: {
                Text(address)
                    .font(.body.monospaced())
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(AppAddressBubble())
            }
            .buttonStyle(SubtlePressButtonStyle())
            .accessibilityLabel(accessibilityLabel)
        }
        .modifier(AppCardSurface())
    }
}

struct VerifiedTransactionSummaryCards: View {
    let review: VerifiedTransactionReview
    var destinationTitle = "Destination"

    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @EnvironmentObject private var priceService: PriceService

    var body: some View {
        VStack(spacing: 12) {
            transactionCard
            ForEach(Array(review.recipients.enumerated()), id: \.offset) { index, recipient in
                addressCard(
                    title: review.recipients.count == 1
                        ? destinationTitle
                        : "Destination \(index + 1)",
                    amountSompi: recipient.amountSompi,
                    address: recipient.address,
                    accessibilityLabel: "Copy destination \(index + 1)"
                )
            }
            ForEach(Array(review.changeOutputs.enumerated()), id: \.element.id) { index, output in
                addressCard(
                    title: changeOutputTitle(index: index, count: review.changeOutputs.count),
                    amountSompi: output.amountSompi,
                    address: output.address,
                    accessibilityLabel: "Copy change address"
                )
            }
            if let draft = review.labelAssignment?.draft, draft.hasSelection {
                labelCard(draft.trimmedText)
            }
        }
    }

    private func labelCard(_ label: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Label")
                .font(.title3.weight(.semibold))

            Text(label)
                .font(.body)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(Color(.tertiarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 15, style: .continuous))
    }

    private func changeOutputTitle(index: Int, count: Int) -> String {
        let title = count == 1 ? "Change" : "Change \(index + 1)"
        return review.transactionType == .decoy && index == 0
            ? "\(title) (Decoy)"
            : title
    }

    private var transactionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Transaction")
                .font(.title3.weight(.semibold))

            valueRow("Amount", value: formatKas(review.recipientTotalSompi))
            Divider()
            valueRow("Fee", value: formatKas(review.feeSompi))
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text("Change")
                    .foregroundStyle(.secondary)

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(formatKas(review.changeSompi))
                        .font(.body.weight(.semibold).monospacedDigit())

                    if let changeAddressSummary {
                        Text(changeAddressSummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.trailing)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
    }

    private var changeAddressSummary: String? {
        switch review.changeOutputs.count {
        case 0: nil
        case 1: "Returning to 1 address"
        default: "Split across \(review.changeOutputs.count) addresses"
        }
    }

    private func addressCard(
        title: String,
        amountSompi: UInt64,
        address: String,
        accessibilityLabel: String
    ) -> some View {
        SendReviewAddressCard(
            title: title, address: address, accessibilityLabel: accessibilityLabel,
            amountText: formatKas(amountSompi), usdText: formatUSD(amountSompi)
        )
    }

    private func valueRow(
        _ title: String,
        value: String
    ) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(.secondary)

            Spacer()

            Text(value)
                .font(.body.weight(.semibold).monospacedDigit())
                .multilineTextAlignment(.trailing)
        }
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func formatUSD(_ sompi: UInt64) -> String? {
        guard let price = priceService.price(for: .usd),
              price.isFinite,
              price > 0 else { return nil }

        let kas = Double(sompi) / 100_000_000
        return (kas * price).formatted(
            .currency(code: "USD")
                .precision(.fractionLength(2))
        )
    }


}


/// Public-only preparation, bound to the exact transaction reviewed by the caller.
struct VaultHardwareSigningSession {
    let originalPSKB: String
    let review: VerifiedTransactionReview
    let network: KaspaNetwork

    @MainActor
    static func prepare(originalPSKB: String, ownerProfileID: UUID, signingKpub: String,
                        chain: UInt32, index: UInt32, network: KaspaNetwork,
                        engine: KasSignerEngine) async throws -> Self {
        let wire = try await engine.prepareVaultSigningPSKB(originalPSKB, chain: chain, index: index,
            network: network, signingKpub: signingKpub)
        let before = try await engine.summarizePSKB(originalPSKB, network: network)
        let summary = try await engine.summarizePSKB(wire, network: network)
        try SignedProtectedVaultFundingVerifier.verifyTransactionContents(unsigned: before, signed: summary)
        guard summary.inputCount == 1, summary.outputCount == 1,
              let input = summary.inputs?.first, let txid = input.txID, let index = input.index,
              let destination = summary.outputs?.first?.address,
              let amount = summary.totalOutputSompi, let fee = summary.feeSompi else {
            throw KasSignerEngine.EngineError.invalidResponse
        }
        let digest = SHA256.hash(data: Data(wire.utf8)).map { String(format: "%02x", $0) }.joined()
        let review = VerifiedTransactionReview(profileID: ownerProfileID, destination: destination,
            amountSompi: amount, feeSompi: fee, changeSompi: 0, selectedInputCount: 1,
            selectedOutpoints: ["\(txid):\(index)"], unsignedPSKB: wire, verifiedDigest: digest,
            selectedInputsVerified: true, destinationVerified: true, changeVerified: true, feeVerified: true)
        return Self(originalPSKB: originalPSKB, review: review, network: network)
    }
}

struct VerifiedSignedPSKBGate {
    private(set) var payload: String?

    var isArmed: Bool {
        payload != nil
    }

    mutating func accept(_ verifiedPSKB: String) {
        payload = verifiedPSKB
    }

    mutating func clear() {
        payload = nil
    }
}

struct VerifiedSigningPreparationView: View {
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var appLockService: AppLockService
    @EnvironmentObject private var coinControlStore: UTXOCoinControlStore

    let review: VerifiedTransactionReview
    let onComplete: () -> Void
    let onBroadcastComplete: ((String) -> Void)?
    let protectedVaultMode: Bool
    let protectedVaultApprovedSpend: Bool
    let vaultSigningNetwork: KaspaNetwork?
    let onVaultBroadcast: ((String) async throws -> String)?
    /// The protected-withdrawal handler retains its own mandatory app-lock authorization.
    /// Delegating the whole action avoids introducing a second authentication prompt.
    let onVaultBroadcastWithAuthentication: ((String) async throws -> String)?
    private var vaultBroadcastHandler: ((String) async throws -> String)? {
        onVaultBroadcastWithAuthentication ?? onVaultBroadcast
    }
    let onVaultReviewChecks: ((String) async throws -> [ProtectedVaultSecurityCheck])?
    let vaultDestinationTitle: String?
    let vaultCommittedDestination: String?

    init(
        review: VerifiedTransactionReview,
        protectedVaultMode: Bool = false,
        protectedVaultApprovedSpend: Bool = false,
        vaultSigningNetwork: KaspaNetwork? = nil,
        onVaultBroadcast: ((String) async throws -> String)? = nil,
        onVaultBroadcastWithAuthentication: ((String) async throws -> String)? = nil,
        onVaultReviewChecks: ((String) async throws -> [ProtectedVaultSecurityCheck])? = nil,
        vaultDestinationTitle: String? = nil,
        vaultCommittedDestination: String? = nil,
        onBroadcastComplete: ((String) -> Void)? = nil,
        onComplete: @escaping () -> Void
    ) {
        self.review = review
        self.protectedVaultMode = protectedVaultMode
        self.vaultSigningNetwork = vaultSigningNetwork
        self.onVaultBroadcast = onVaultBroadcast
        self.onVaultBroadcastWithAuthentication = onVaultBroadcastWithAuthentication
        self.onVaultReviewChecks = onVaultReviewChecks
        self.vaultDestinationTitle = vaultDestinationTitle
        self.vaultCommittedDestination = vaultCommittedDestination
        self.protectedVaultApprovedSpend = protectedVaultApprovedSpend
        self.onBroadcastComplete = onBroadcastComplete
        self.onComplete = onComplete
    }

    @State private var qrFrames: [KasSeeQRFrame] = []
    @State private var frameIndex = 0
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var isPlaying = true
    @State private var showingSignedQRScanner = false
    @State private var decoderProgressCount = 0
    @State private var decoderProgressTotal = 0
    @State private var decoderBits: [Bool] = []
    @State private var signedPayload: String?
    @State private var originalHardwarePSKB: String?
    @State private var signingContext: VaultRefreshCoordinator.Context?
    @State private var signingProfileID: UUID?
    @State private var originalRelayKSPT: String?
    @State private var signedBroadcastGate = VerifiedSignedPSKBGate()
    @State private var isAuthorizingBroadcast = false
    @State private var isBroadcastingSignedTransaction = false
    @State private var broadcastTransactionID: String?
    @State private var showingBroadcastSuccess = false
    @State private var showingBroadcastReview = false
    @State private var signedReviewChecks: [ProtectedVaultSecurityCheck] = []
    @State private var scanErrorMessage: String?
    @State private var isStartingScanner = false
    @State private var signedScanFeedback: QRScanFeedback = .idle
    @State private var lastScannedFrame: String?
    @State private var lastProgressCount = 0

    private var framePlaybackTaskID: String {
        "\(isPlaying)-\(frameIndex)-\(qrFrames.count)"
    }

    private var currentSigningContext: VaultRefreshCoordinator.Context {
        .init(network: preferences.network.rawValue, node: preferences.nodeConfiguration)
    }

    private func verifySigningContext() throws {
        guard signingContext == currentSigningContext,
              signingProfileID == walletStore.selectedProfileID else {
            throw KasSignerEngine.EngineError.javascript("The account or network changed. Go back and try again.")
        }
    }

    private func invalidateSigningContext() {
        qrFrames = []
        originalRelayKSPT = nil
        originalHardwarePSKB = nil
        signedBroadcastGate.clear()
        signedReviewChecks = []
        signedPayload = nil
        showingSignedQRScanner = false
        showingBroadcastReview = false
        errorMessage = "The account or network changed. Go back and try again."
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                signingCard
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(showingBroadcastReview ? "Review Transaction" : "Signing")
        .navigationBarBackButtonHidden(isAuthorizingBroadcast || isBroadcastingSignedTransaction)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            if preferences.network == .testnet10 {
                ToolbarItem(placement: .topBarTrailing) {
                    Text("Testnet 10").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: currentSigningContext) { _, _ in invalidateSigningContext() }
        .onChange(of: walletStore.selectedProfileID) { _, _ in invalidateSigningContext() }
        .task {
            await loadQRFrames()
        }
        .task(id: framePlaybackTaskID) {
            guard isPlaying,
                  qrFrames.count > 1,
                  qrFrames.indices.contains(frameIndex)
            else { return }

            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }

            guard isPlaying,
                  qrFrames.count > 1,
                  qrFrames.indices.contains(frameIndex)
            else { return }
            frameIndex = (frameIndex + 1) % qrFrames.count
        }
        .sheet(isPresented: $showingSignedQRScanner) {
            QRScannerView(
                feedback: signedScanFeedback,
                progressText: decoderProgressTotal > 0
                    ? "\(decoderProgressCount) / \(decoderProgressTotal) frames"
                    : "Scan signed transaction frames"
            ) { scannedFrame in
                Task {
                    await processSignedQRFrame(scannedFrame)
                }
            }
        }

        .fullScreenCover(isPresented: $showingBroadcastSuccess) {
            if let transactionID = broadcastTransactionID {
                BroadcastSuccessView(
                    transactionID: transactionID,
                    onDone: {
                        showingBroadcastSuccess = false
                        onComplete()
                    }
                )
            }
        }
}

    @ViewBuilder
    private var signingCard: some View {
        VStack(spacing: 14) {
            if loading {
                ProgressView()
                    .padding(.vertical, 80)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundStyle(.orange)

                    Text("Signing QR could not be generated")
                        .font(.headline)

                    Text(errorMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    Button("Try Again") {
                        Task {
                            await loadQRFrames()
                        }
                    }
                    .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else if showingBroadcastReview {
                VStack(spacing: 20) {
                    VerifiedTransactionSummaryCards(review: review, destinationTitle: vaultDestinationTitle ?? "Destination")
                    if let vaultCommittedDestination {
                        SendReviewAddressCard(title: "Committed Destination", address: vaultCommittedDestination,
                            accessibilityLabel: "Copy committed destination address")
                    }
                    if onVaultReviewChecks != nil {
                        ProtectedVaultSecurityChecksCard(checks: signedReviewChecks)
                    } else if protectedVaultMode {
                        Label(
                            "M5 signatures present and transaction contents verified",
                            systemImage: "checkmark.circle.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.62, blue: 0.57))

                        Text(vaultSigningNetwork != nil ? "Confirm the M5 review matched this withdrawal." : "Broadcast only after confirming the M5 review matched this funding transaction.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    broadcastButton

                    if let scanErrorMessage {
                        Text(scanErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                }
            } else if let currentFrame {
                Text("Scan with KasSigner M5")
                    .font(.title3.weight(.semibold))

                SharedSVGQRCodeView(svg: currentFrame.svg)
                    .frame(maxWidth: 304)
                    .aspectRatio(1, contentMode: .fit)
                    .padding(10)
                    .background(Color.white)
                    .clipShape(
                        RoundedRectangle(
                            cornerRadius: 8,
                            style: .continuous
                        )
                    )
                    .overlay {
                        RoundedRectangle(
                            cornerRadius: 8,
                            style: .continuous
                        )
                        .stroke(
                            Color(
                                red: 0.33,
                                green: 0.93,
                                blue: 0.86
                            ),
                            lineWidth: 2.5
                        )
                    }

                Text(
                    "Frame \(currentFrame.frameNumber + 1) of "
                        + "\(currentFrame.totalFrames)"
                )
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)

                HStack(spacing: 20) {

                    Button {
                        frameIndex = (frameIndex - 1 + qrFrames.count) % qrFrames.count
                    } label: {
                        Image(systemName: "backward.end.fill")
                    }
                    .buttonStyle(.bordered)

                    Button {
                        isPlaying.toggle()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        frameIndex = (frameIndex + 1) % qrFrames.count
                    } label: {
                        Image(systemName: "forward.end.fill")
                    }
                    .buttonStyle(.bordered)

                }

                Divider()
                    .padding(.vertical, 4)

                Button {
                    Task {
                        await beginSignedQRScan()
                    }
                } label: {
                    if isStartingScanner {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    } else {
                        Text("Scan Signed Transaction")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                }
                .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: protectedVaultMode))
                .disabled(isStartingScanner)

                if decoderProgressTotal > 0 {
                    VStack(spacing: 10) {
                        Text(
                            "\(decoderProgressCount) of "
                                + "\(decoderProgressTotal) frames received"
                        )
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)

                        LazyVGrid(
                            columns: [
                                GridItem(
                                    .adaptive(minimum: 12),
                                    spacing: 7
                                )
                            ],
                            spacing: 7
                        ) {
                            ForEach(
                                Array(decoderBits.enumerated()),
                                id: \.offset
                            ) { _, received in
                                Circle()
                                    .fill(
                                        received
                                            ? Color(
                                                red: 0.20,
                                                green: 0.62,
                                                blue: 0.57
                                            )
                                            : Color.secondary.opacity(0.22)
                                    )
                                    .frame(width: 10, height: 10)
                            }
                        }
                    }
                }

                if signedPayload != nil {
                    Label(
                        "Signed transaction QR received",
                        systemImage: "checkmark.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        Color(
                            red: 0.20,
                            green: 0.62,
                            blue: 0.57
                        )
                    )

                    broadcastButton


                }

                if let scanErrorMessage {
                    Text(scanErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(showingBroadcastReview ? 0 : 16)
        .background(
            showingBroadcastReview
                ? Color.clear
                : Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
    }

    private var currentFrame: KasSeeQRFrame? {
        guard qrFrames.indices.contains(frameIndex) else { return nil }
        return qrFrames[frameIndex]
    }

    @MainActor
    private func beginSignedQRScan() async {
        guard !isStartingScanner else { return }

        isStartingScanner = true
        scanErrorMessage = nil
        signedPayload = nil
        signedBroadcastGate.clear()
        signedReviewChecks = []
        broadcastTransactionID = nil
        isBroadcastingSignedTransaction = false
        decoderProgressCount = 0
        decoderProgressTotal = 0
        decoderBits = []
        lastProgressCount = 0
        lastScannedFrame = nil
        signedScanFeedback = .idle

        do {
            try await engine.resetQRDecoder()
            showingSignedQRScanner = true
        } catch {
            scanErrorMessage = error.localizedDescription
        }

        isStartingScanner = false
    }



    @ViewBuilder
    private var broadcastButton: some View {
        if signedBroadcastGate.isArmed &&
            broadcastTransactionID == nil {
            Button {
                Task {
                    await broadcastSignedTransaction()
                }
            } label: {
                BroadcastTransactionLabel(
                    isBusy: isAuthorizingBroadcast || isBroadcastingSignedTransaction,
                    title: broadcastButtonTitle
                )
                .padding(.vertical, 12)
            }
            .modifier(ProtectedVaultActionButtonModifier(isProtectedVault: protectedVaultMode))
            .disabled(isAuthorizingBroadcast || isBroadcastingSignedTransaction)
        }
    }

    private var broadcastButtonTitle: String {
        if isAuthorizingBroadcast {
            return "Authenticating…"
        }
        if isBroadcastingSignedTransaction {
            return "Broadcasting…"
        }
        return "Broadcast Transaction"
    }

    @MainActor
    private func refreshWalletAfterBroadcast() async {
        await syncService.refreshAfterBroadcast(
            profileID: review.profileID,
            walletStore: walletStore,
            protectedVaultStore: protectedVaultStore,
            engine: engine,
            preferences: preferences
        )
    }

    @MainActor
    private func broadcastSignedTransaction() async {
        guard let verifiedSignedPSKBForBroadcast = signedBroadcastGate.payload,
              !isAuthorizingBroadcast,
              !isBroadcastingSignedTransaction
        else {
            return
        }

        do { try verifySigningContext() } catch { scanErrorMessage = error.localizedDescription; return }
        if let onVaultBroadcastWithAuthentication {
            // This existing handler verifies live inputs, authorizes with AppLockService,
            // rechecks context, verifies signatures, and only then submits the transaction.
            await performVaultBroadcast(verifiedSignedPSKBForBroadcast, action: onVaultBroadcastWithAuthentication)
            return
        }
        scanErrorMessage = nil
        isAuthorizingBroadcast = true
        let isAuthorized = await appLockService.authorizeTransactionBroadcast()
        isAuthorizingBroadcast = false

        do { try verifySigningContext() } catch { scanErrorMessage = error.localizedDescription; return }
        guard isAuthorized else {
            if let authenticationError = appLockService.authenticationError {
                scanErrorMessage = "Authentication failed: \(authenticationError)"
            }
            return
        }

        if let onVaultBroadcast {
            await performVaultBroadcast(verifiedSignedPSKBForBroadcast, action: onVaultBroadcast)
            return
        }

        guard let snapshot = syncService.snapshot else {
            scanErrorMessage =
                "No active Kaspa node is available for broadcasting."
            return
        }

        let wsURL = snapshot.nodeURL
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

        guard !wsURL.isEmpty else {
            scanErrorMessage =
                "No active Kaspa node is available for broadcasting."
            return
        }

        isBroadcastingSignedTransaction = true
        scanErrorMessage = nil

        defer {
            isBroadcastingSignedTransaction = false
        }

        do {
            // Use the final signed output order for outpoint labels. The signer
            // may return outputs in a different order from the original draft.
            let labelsForBroadcast: BroadcastLabelAssignment?
            if let requested = review.labelAssignment {
                let network: KaspaNetwork = requested.profile.network == "testnet-10" ? .testnet10 : .mainnet
                let summary = try await engine.summarizePSKB(verifiedSignedPSKBForBroadcast, network: network)
                guard let outputs = summary.outputs else { throw SendVerificationError.missingOutputs }
                labelsForBroadcast = BroadcastLabelAssignment.make(
                    profile: requested.profile, draft: requested.draft,
                    changeOutputs: requested.changeOutputs, outputs: outputs
                )
            } else {
                labelsForBroadcast = nil
            }
            let rawTransactionID: String
            try verifySigningContext()
            if walletStore.profiles.first(where: { $0.id == review.profileID })?.isKip22Wallet == true {
                rawTransactionID = try await engine.broadcastKip22PSKB(verifiedSignedPSKBForBroadcast,
                    nodeConfiguration: preferences.nodeConfiguration)
            } else if protectedVaultMode || preferences.network == .testnet10 {
                rawTransactionID = try await engine.broadcastSignedPSKB(
                    verifiedSignedPSKBForBroadcast,
                    nodeConfiguration: preferences.nodeConfiguration
                )
            } else {
                rawTransactionID = try await engine.finalizeAndBroadcastPSKB(
                    verifiedSignedPSKBForBroadcast, wsURL: wsURL
                )
            }
            let transactionID = rawTransactionID.trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines
            )

            coinControlStore.saveBroadcastLabels(labelsForBroadcast, transactionID: transactionID)
            let recorded = walletStore.recordBroadcastedTransaction(
                profileID: review.profileID,
                transactionID: transactionID,
                destination: review.recipients.count == 1
                    ? review.destination
                    : "\(review.recipients.count) Destinations",
                amountSompi: review.recipientTotalSompi,
                feeSompi: review.feeSompi,
                committedChangeIndices: review.changeOutputs.map(\.addressIndex)
            )
            guard recorded else {
                scanErrorMessage =
                    "The transaction was broadcast, but its local change-address state could not be updated. Refresh the wallet before sending again."
                return
            }
            broadcastTransactionID = transactionID
            onBroadcastComplete?(transactionID)
            showingBroadcastSuccess = true

            Task {
                await refreshWalletAfterBroadcast()
            }
        } catch {
            scanErrorMessage =
                "Broadcast failed: \(error.localizedDescription)"
        }
    }

    @MainActor
    private func performVaultBroadcast(_ signed: String, action: (String) async throws -> String) async {
        isBroadcastingSignedTransaction = true
        scanErrorMessage = nil
        defer { isBroadcastingSignedTransaction = false }
        do {
            let transactionID = try await action(signed)
            broadcastTransactionID = transactionID
            signedBroadcastGate.clear()
            if let onBroadcastComplete { onBroadcastComplete(transactionID) }
            else { showingBroadcastSuccess = true }
            Task { await refreshWalletAfterBroadcast() }
        } catch {
            scanErrorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func processSignedQRFrame(_ scannedFrame: String) async {
        guard showingSignedQRScanner else { return }

        let normalizedFrame = scannedFrame
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

        guard !normalizedFrame.isEmpty else { return }

        // The camera sees the same displayed M5 frame many times.
        // Ignore identical consecutive reads instead of repeatedly decoding it.
        guard normalizedFrame != lastScannedFrame else { return }
        lastScannedFrame = normalizedFrame

        do {
            let frameHex: String

            if normalizedFrame.hasPrefix("KSBIN:") {
                frameHex = String(
                    normalizedFrame.dropFirst("KSBIN:".count)
                )

            } else {
                frameHex = normalizedFrame.utf8
                    .map { String(format: "%02x", $0) }
                    .joined()

            }

            if let completedPayload = try await engine.decodeQRFrame(
                frameHex
            ) {
                signedBroadcastGate.clear()
                let signedKSPT = completedPayload
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)

                let currentDigest = SHA256.hash(
                    data: Data(review.unsignedPSKB.utf8)
                )
                .map { String(format: "%02x", $0) }
                .joined()
                guard currentDigest == review.verifiedDigest else {
                    throw SendVerificationError.integrityCheckFailed
                }
                try verifySigningContext()
                guard let originalRelayKSPT, let originalHardwarePSKB else {
                    throw SendVerificationError.missingOriginalRelay
                }

                let isKip22 = walletStore.profiles.first(where: { $0.id == review.profileID })?.isKip22Wallet == true
                let mergedPSKB = try await (isKip22
                    ? engine.mergeKip22Hardware(originalHardwarePSKB, signed: signedKSPT)
                    : engine.verifyAndMergeSignedKSPTIntoPSKB(
                    signedKSPTHex: signedKSPT,
                    originalRelayKSPTHex: originalRelayKSPT,
                    originalPSKBHex: originalHardwarePSKB
                ))

                try verifySigningContext()
                if isKip22 {
                    try await engine.finalizeKip22PSKB(mergedPSKB)
                } else if protectedVaultMode || preferences.network == .testnet10 {
                    let unsignedSummary = try await engine.summarizePSKB(review.unsignedPSKB, network: vaultSigningNetwork ?? preferences.network)
                    let signedSummary = try await engine.summarizePSKB(mergedPSKB, network: vaultSigningNetwork ?? preferences.network)
                    try SignedProtectedVaultFundingVerifier.verify(
                        unsigned: unsignedSummary, signed: signedSummary
                    )
                    if protectedVaultApprovedSpend || vaultSigningNetwork != nil {
                        try await engine.verifyProtectedVaultApprovedSignature(mergedPSKB)
                    } else {
                        try await engine.verifyStandardPSKBSignatures(mergedPSKB)
                    }
                } else {
                    try await verifyFinalAddresses(in: mergedPSKB)
                }

                if let vaultSigningNetwork {
                    guard preferences.network == vaultSigningNetwork, vaultBroadcastHandler != nil else {
                        throw SendVerificationError.integrityCheckFailed
                    }
                    _ = try await engine.vaultTransactionPolicy(mergedPSKB)
                }
                let completedChecks: [ProtectedVaultSecurityCheck]
                if let onVaultReviewChecks {
                    completedChecks = try await onVaultReviewChecks(mergedPSKB)
                    guard !completedChecks.isEmpty, completedChecks.allSatisfy({ $0.passed == true }) else {
                        throw SendVerificationError.integrityCheckFailed
                    }
                } else { completedChecks = [] }
                try verifySigningContext()
                signedReviewChecks = completedChecks
                signedBroadcastGate.accept(mergedPSKB)
                signedPayload = mergedPSKB
                signedScanFeedback = .accepted


                showingSignedQRScanner = false
                showingBroadcastReview = true
                decoderProgressCount = max(
                    decoderProgressTotal,
                    lastProgressCount
                )
                decoderBits = Array(
                    repeating: true,
                    count: max(
                        decoderProgressTotal,
                        decoderBits.count
                    )
                )
                return
            }

            let progress = try await engine.decoderProgress()


            decoderProgressCount = progress.count
            decoderProgressTotal = progress.total
            decoderBits = progress.bits

            if progress.count > lastProgressCount {
                lastProgressCount = progress.count
                signedScanFeedback = .accepted


                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 450_000_000
                    )
                    if showingSignedQRScanner {
                        signedScanFeedback = .idle
                    }
                }
            } else {
                signedScanFeedback = .rejected

                Task { @MainActor in
                    try? await Task.sleep(
                        nanoseconds: 300_000_000
                    )
                    if showingSignedQRScanner {
                        signedScanFeedback = .idle
                    }
                }
            }

        } catch {
            signedBroadcastGate.clear()
            signedPayload = nil
            signedReviewChecks = []
            signedScanFeedback = .rejected
            scanErrorMessage = error.localizedDescription


            // Permit the same displayed M5 frame to be retried after an error.
            lastScannedFrame = nil
        }
    }

    @MainActor
    private func verifyFinalAddresses(in mergedPSKB: String) async throws {
        let summary = try await engine.summarizePSKB(mergedPSKB, network: preferences.network)
        guard let outputs = summary.outputs else {
            throw SendVerificationError.missingOutputs
        }

        var expected: [String: Int] = [:]
        for recipient in review.recipients {
            let address = recipient.address
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            expected["\(address)|\(recipient.amountSompi)", default: 0] += 1
        }
        for output in review.changeOutputs {
            expected["\(output.id)|\(output.amountSompi)", default: 0] += 1
        }
        var actual: [String: Int] = [:]
        for output in outputs {
            guard let address = output.address?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased(),
                  let amount = output.amountSompi
            else { throw SendVerificationError.invalidOutput }
            actual["\(address)|\(amount)", default: 0] += 1
        }
        let amountAndChange = review.recipientTotalSompi.addingReportingOverflow(review.changeSompi)
        let expectedInput = amountAndChange.partialValue.addingReportingOverflow(review.feeSompi)
        guard !amountAndChange.overflow,
              !expectedInput.overflow,
              actual == expected,
              outputs.count == review.recipients.count + review.changeOutputs.count,
              summary.totalInputSompi == expectedInput.partialValue,
              summary.totalOutputSompi == amountAndChange.partialValue,
              summary.feeSompi == review.feeSompi
        else {
            throw SendVerificationError.changeAddressMismatch
        }
    }

    @MainActor
    private func loadQRFrames() async {
        loading = true
        if signingContext == nil {
            signingContext = currentSigningContext
            signingProfileID = walletStore.selectedProfileID
        }
        errorMessage = nil
        frameIndex = 0
        isPlaying = true

        let currentDigest = SHA256.hash(
            data: Data(review.unsignedPSKB.utf8)
        )
        .map { String(format: "%02x", $0) }
        .joined()

        guard currentDigest == review.verifiedDigest else {
            loading = false
            errorMessage = "Verified transaction integrity check failed."
            return
        }

        do {
            try verifySigningContext()
            guard walletStore.profiles.contains(where: { $0.id == review.profileID && $0.network == preferences.network.rawValue }) else {
                throw SendVerificationError.integrityCheckFailed
            }
            var hardwarePSKB = review.unsignedPSKB
            let isKip22 = walletStore.profiles.first(where: { $0.id == review.profileID })?.isKip22Wallet == true
            if isKip22 && (protectedVaultMode || vaultBroadcastHandler != nil || vaultSigningNetwork != nil) {
                throw KasSignerEngine.EngineError.javascript("KIP-22 M5 does not support vault transactions.")
            }
            if !isKip22 && vaultSigningNetwork == nil && (preferences.network == .testnet10 || vaultBroadcastHandler != nil) {
                guard let profile = walletStore.profiles.first(where: { $0.id == review.profileID }) else {
                    throw SendVerificationError.integrityCheckFailed
                }
                hardwarePSKB = try await engine.prepareNetworkSigningPSKB(hardwarePSKB, profile: profile, network: preferences.network)
                let before = try await engine.summarizePSKB(review.unsignedPSKB, network: preferences.network)
                let after = try await engine.summarizePSKB(hardwarePSKB, network: preferences.network)
                try SignedProtectedVaultFundingVerifier.verifyTransactionContents(unsigned: before, signed: after)
            }
            try verifySigningContext()
            let compactKSPT = try await (isKip22
                ? engine.kip22HardwareRequest(hardwarePSKB)
                : engine.relayPSKBToKSPT(hardwarePSKB))
            if vaultBroadcastHandler != nil {
                guard protectedVaultMode else {
                    throw SendVerificationError.integrityCheckFailed
                }
            }
            if vaultBroadcastHandler != nil && vaultSigningNetwork == nil {
                guard String(compactKSPT.dropFirst(8).prefix(6)) == (preferences.network == .mainnet ? "070000" : "070001") else {
                    throw SendVerificationError.integrityCheckFailed
                }
            }
            if let vaultSigningNetwork {
                guard preferences.network == vaultSigningNetwork, vaultBroadcastHandler != nil,
                      String(compactKSPT.dropFirst(8).prefix(2)) == "05" else {
                    throw SendVerificationError.integrityCheckFailed
                }
            }
            try verifySigningContext()
            originalHardwarePSKB = hardwarePSKB
            originalRelayKSPT = compactKSPT

            let generatedFrames = try await engine.generateQRFrames(
                from: compactKSPT
            )

            guard !generatedFrames.isEmpty,
                  generatedFrames.allSatisfy({ !$0.svg.isEmpty })
            else {
                throw SigningQRGenerationError.emptyFrames
            }

            try verifySigningContext()
            qrFrames = generatedFrames
            loading = false
        } catch {
            qrFrames = []
            originalRelayKSPT = nil
            loading = false
            errorMessage = error.localizedDescription
        }
    }
}

struct BroadcastSuccessView: View {
    @EnvironmentObject private var preferences: AppPreferences
    let transactionID: String
    var localRecordWarning: String? = nil
    var fadesOnDone = false
    var onDoneStarted: () -> Void = {}
    let onDone: () -> Void
    @State private var isFadingOut = false

    private let dismissalAnimationDuration = 0.25

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                Spacer()

                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 72, weight: .semibold))
                    .foregroundStyle(
                        Color(
                            red: 0.20,
                            green: 0.62,
                            blue: 0.57
                        )
                    )

                VStack(spacing: 10) {
                    Text("Transaction Broadcasted")
                        .font(.title2.weight(.bold))

                    Text(
                        "Your transaction was successfully broadcasted "
                        + "to the Kaspa network."
                    )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                    if let localRecordWarning {
                        Text(localRecordWarning)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Transaction ID")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    Link(
                        destination: preferences.explorer.transactionURL(
                            transactionID, network: preferences.network
                        )
                    ) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(transactionID)
                                .font(.caption.monospaced())
                                .multilineTextAlignment(.leading)

                            Image(systemName: "arrow.up.right")
                                .font(.caption.weight(.semibold))
                        }
                        .frame(
                            maxWidth: .infinity,
                            alignment: .leading
                        )
                    }
                    .accessibilityHint(
                        "Opens in \(preferences.explorer.title)"
                    )
                }
                .padding(16)
                .background(
                    RoundedRectangle(
                        cornerRadius: 16,
                        style: .continuous
                    )
                    .fill(.thinMaterial)
                )

                Spacer()

                Button("OK") {
                    guard fadesOnDone else {
                        onDone()
                        return
                    }
                    onDoneStarted()
                    isFadingOut = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        onDone()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity)
                .disabled(isFadingOut)
            }
            .padding(20)
            .navigationBarBackButtonHidden(true)
        }
        .background(Color.black.ignoresSafeArea())
        .opacity(isFadingOut ? 0 : 1)
        .animation(
            fadesOnDone ? .easeInOut(duration: dismissalAnimationDuration) : nil,
            value: isFadingOut
        )
        .presentationBackground(fadesOnDone ? .clear : Color(.systemBackground))
    }
}


private struct SharedSVGQRCodeView: UIViewRepresentable {
    let svg: String

    final class Coordinator {
        var lastSVG: String?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false

        let webView = WKWebView(
            frame: .zero,
            configuration: configuration
        )

        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.backgroundColor = .clear
        webView.isUserInteractionEnabled = false

        return webView
    }

    func updateUIView(
        _ webView: WKWebView,
        context: Context
    ) {
        guard context.coordinator.lastSVG != svg else { return }
        context.coordinator.lastSVG = svg

        let html = """
        <!doctype html>
        <html>
        <head>
            <meta name="viewport"
                  content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
            <style>
                html, body {
                    margin: 0;
                    padding: 0;
                    width: 100%;
                    height: 100%;
                    overflow: hidden;
                    background: #ffffff;
                }

                body {
                    display: flex;
                    align-items: center;
                    justify-content: center;
                }

                svg {
                    display: block;
                    width: 100%;
                    height: 100%;
                    shape-rendering: crispEdges;
                }
            </style>
        </head>
        <body>
            \(svg)
        </body>
        </html>
        """

        webView.loadHTMLString(html, baseURL: nil)
    }
}

private enum SigningQRGenerationError: LocalizedError {
    case emptyFrames

    var errorDescription: String? {
        switch self {
        case .emptyFrames:
            return "The QR encoder returned no usable frames."
        }
    }
}

private enum SendVerificationError: LocalizedError {
    case inputCountMismatch
    case missingInputOutpoint
    case inputOutpointMismatch
    case missingOutputs
    case destinationMismatch
    case invalidOutput
    case unknownOutput
    case invalidFeeArithmetic
    case allocationNeedsValidAmount
    case customFeeMismatch
    case changeAddressUnavailable
    case changeAddressMismatch
    case changeAmountMismatch
    case walletStateChanged
    case integrityCheckFailed
    case missingOriginalRelay

    var errorDescription: String? {
        switch self {
        case .inputCountMismatch:
            return "The built transaction input count does not match the selected UTXOs."
        case .missingInputOutpoint:
            return "The built transaction contains an input without a valid outpoint."
        case .inputOutpointMismatch:
            return "The built transaction inputs do not exactly match the selected UTXOs."
        case .missingOutputs:
            return "The built transaction contains no outputs."
        case .destinationMismatch:
            return "The built transaction destination or amount does not match."
        case .invalidOutput:
            return "The built transaction contains an invalid output."
        case .unknownOutput:
            return "The built transaction contains an unknown output."
        case .invalidFeeArithmetic:
            return "The built transaction fee arithmetic is invalid."
        case .allocationNeedsValidAmount:
            return "Enter a valid destination and amount before allocating change."
        case .customFeeMismatch:
            return "The fee encoded in the transaction does not match the custom fee you entered."
        case .changeAddressUnavailable:
            return "No unused change address is available. Refresh the wallet and try again."
        case .changeAddressMismatch:
            return "The transaction does not match the approved change outputs."
        case .changeAmountMismatch:
            return "Change amounts do not equal available change."
        case .walletStateChanged:
            return "The wallet address state changed. Return to the wallet and try again."
        case .integrityCheckFailed:
            return "The verified transaction changed before the signed response was accepted."
        case .missingOriginalRelay:
            return "The approved signing request is no longer available. Generate it again."
        }
    }
}

@MainActor
func changeAddressFreshnessWarning(
    for outputs: [PlannedChangeOutput],
    profileID: UUID,
    walletStore: WalletStore,
    checkStatus: @escaping @Sendable (String) async throws -> AddressUsageStatus = {
        try await AddressUsageChecker.shared.status(for: $0)
    }
) async -> String? {
    var usedIndices: [Int] = []
    var uncheckedIndices: [Int] = []
    let toCheck = outputs.filter { output in
        if walletStore.isChangeAddressLocallyUsed(output.address, profileID: profileID) {
            usedIndices.append(output.addressIndex + 1)
            return false
        }
        return true
    }

    let checked = await withTaskGroup(
        of: (Int, AddressUsageStatus).self,
        returning: [(Int, AddressUsageStatus)].self
    ) { group in
        for output in toCheck {
            group.addTask {
                let status = (try? await checkStatus(output.address))
                    ?? .unavailable
                return (output.addressIndex + 1, status)
            }
        }
        var results: [(Int, AddressUsageStatus)] = []
        for await result in group {
            results.append(result)
        }
        return results
    }
    for (index, status) in checked {
        switch status {
        case .used: usedIndices.append(index)
        case .fresh: break
        case .checking, .unavailable: uncheckedIndices.append(index)
        }
    }

    var messages: [String] = []
    if !usedIndices.isEmpty {
        let addresses = usedIndices.sorted().map { "#\($0)" }.joined(separator: ", ")
        if usedIndices.count == 1 {
            messages.append("Change address \(addresses) has been used before.")
        } else {
            messages.append("Change addresses \(addresses) have been used before.")
        }
    }
    if !uncheckedIndices.isEmpty {
        let addresses = uncheckedIndices.sorted().map { "#\($0)" }.joined(separator: ", ")
        if uncheckedIndices.count == 1 {
            messages.append("Freshness could not be verified for change address \(addresses).")
        } else {
            messages.append("Freshness could not be verified for change addresses \(addresses).")
        }
    }
    guard !messages.isEmpty else { return nil }
    if usedIndices.count + uncheckedIndices.count == 1 {
        messages.append("Using this address may reduce transaction privacy. You can choose a different address or continue anyway.")
    } else {
        messages.append("Using these addresses may reduce transaction privacy. You can choose different addresses or continue anyway.")
    }
    return messages.joined(separator: " ")
}

/// Single-output covenant funding picker; freshness warnings use normal sending's policy.
struct CovenantChangeAddressPickerView: View {
    @EnvironmentObject private var notificationSettings: NotificationSettings
    let profile: WalletProfile
    @Binding var selectedIndex: Int?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var preferences: AppPreferences
    @State private var isChecking = false
    @State private var pendingSelection: PlannedChangeOutput?
    @State private var freshnessWarning: String?
    @State private var selectionTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(profile.changeAddresses.indices, id: \.self) { index in
                        ChangeAddressSelectionRow(index: index, address: profile.changeAddresses[index],
                            isSelected: index == (pendingSelection?.addressIndex ?? selectedIndex ?? profile.nextChangeIndex),
                            isTracked: notificationSettings.isTracking(address: profile.changeAddresses[index], network: profile.network),
                            isLocallyUsed: walletStore.isChangeAddressLocallyUsed(profile.changeAddresses[index], profileID: profile.id),
                            allowsUnverifiedSelection: true) {
                                checkSelection(index)
                            }
                            .id(index)
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }
                .disabled(isChecking)
                .navigationTitle("Change Address")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    let target = selectedIndex ?? profile.nextChangeIndex
                    guard profile.changeAddresses.indices.contains(target) else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
                .confirmationDialog("Change address freshness", isPresented: Binding(
                    get: { freshnessWarning != nil },
                    set: { if !$0 { freshnessWarning = nil } }
                )) {
                    Button("Continue Anyway", role: .destructive) {
                        if let pendingSelection { applySelection(pendingSelection) }
                    }
                    Button("Choose Different Addresses", role: .cancel) {
                        pendingSelection = nil
                        freshnessWarning = nil
                    }
                } message: {
                    Text(freshnessWarning ?? "")
                }
            }
        }
        .onDisappear { selectionTask?.cancel(); pendingSelection = nil }
        .onChange(of: walletStore.selectedProfileID) { _, _ in dismiss() }
        .onChange(of: preferences.network) { _, _ in dismiss() }
    }

    private func isCurrent(_ output: PlannedChangeOutput) -> Bool {
        guard walletStore.selectedProfileID == profile.id,
              preferences.network.rawValue == profile.network,
              let current = walletStore.profiles.first(where: { $0.id == profile.id }),
              current.changeAddresses.indices.contains(output.addressIndex) else { return false }
        return current.changeAddresses[output.addressIndex] == output.address
    }

    private func checkSelection(_ index: Int) {
        guard !isChecking, profile.changeAddresses.indices.contains(index) else { return }
        let output = PlannedChangeOutput(addressIndex: index, address: profile.changeAddresses[index], amountSompi: 0)
        guard isCurrent(output) else { return }
        pendingSelection = nil
        isChecking = true
        selectionTask = Task { @MainActor in
            defer { isChecking = false }
            let warning = await changeAddressFreshnessWarning(for: [output], profileID: profile.id, walletStore: walletStore)
            guard !Task.isCancelled, isCurrent(output) else { return }
            if let warning {
                pendingSelection = output
                freshnessWarning = warning
            } else { applySelection(output) }
        }
    }

    private func applySelection(_ output: PlannedChangeOutput) {
        guard isCurrent(output) else { return }
        selectedIndex = output.addressIndex
        dismiss()
    }
}

private struct ChangeAddressPickerView: View {
    @EnvironmentObject private var notificationSettings: NotificationSettings
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var walletStore: WalletStore
    let profileID: UUID
    let transactionType: SendTransactionType
    let availableChangeSompi: UInt64
    let matchingDecoySompi: UInt64?
    @Binding var selectedOutputs: [PlannedChangeOutput]
    let resolvePlan: ([PlannedChangeOutput]) async throws -> (
        outputs: [PlannedChangeOutput],
        plan: ChangeFeePlan
    )
    let preparePrivacyPlan: ([PlannedChangeOutput]) async throws -> (
        outputs: [PlannedChangeOutput],
        plan: ChangeFeePlan
    )
    let completeStandardSelection: ([PlannedChangeOutput]) -> Void
    let completePlan: ([PlannedChangeOutput], ChangeFeePlan) -> Void
    @State private var draftOutputs: [PlannedChangeOutput] = []
    @State private var isGenerating = false
    @State private var generationError: String?
    @State private var selectionError: String?
    @State private var freshnessWarning: String?
    @State private var warnedOutputIDs: [String]?
    @State private var showingAllocation = false
    @State private var isResolvingSelection = false
    @State private var preparedPlan: ChangeFeePlan?

    init(
        profileID: UUID,
        transactionType: SendTransactionType,
        availableChangeSompi: UInt64,
        matchingDecoySompi: UInt64?,
        selectedOutputs: Binding<[PlannedChangeOutput]>,
        resolvePlan: @escaping ([PlannedChangeOutput]) async throws -> (
            outputs: [PlannedChangeOutput],
            plan: ChangeFeePlan
        ),
        preparePrivacyPlan: @escaping ([PlannedChangeOutput]) async throws -> (
            outputs: [PlannedChangeOutput],
            plan: ChangeFeePlan
        ),
        completeStandardSelection: @escaping ([PlannedChangeOutput]) -> Void,
        completePlan: @escaping ([PlannedChangeOutput], ChangeFeePlan) -> Void
    ) {
        self.profileID = profileID
        self.transactionType = transactionType
        self.availableChangeSompi = availableChangeSompi
        self.matchingDecoySompi = matchingDecoySompi
        _selectedOutputs = selectedOutputs
        self.resolvePlan = resolvePlan
        self.preparePrivacyPlan = preparePrivacyPlan
        self.completeStandardSelection = completeStandardSelection
        self.completePlan = completePlan
        _draftOutputs = State(initialValue: selectedOutputs.wrappedValue)
    }

    private var profile: WalletProfile? {
        walletStore.profiles.first { $0.id == profileID }
    }

    private var minimumSelectionCount: Int {
        switch transactionType {
        case .standard: 1
        case .privacyFocused: 2
        case .decoy: 4
        }
    }

    private var maximumSelectionCount: Int {
        switch transactionType {
        case .standard: 1
        case .privacyFocused: 4
        case .decoy: 4
        }
    }

    private var selectionCountIsValid: Bool {
        (minimumSelectionCount...maximumSelectionCount).contains(draftOutputs.count)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if let profile {
                        addressRows(profile)
                        generateButton(profile)
                    }
                }
                .navigationTitle("Change Addresses")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear {
                    let target = draftOutputs.first?.addressIndex
                        ?? profile?.nextChangeIndex
                    guard let target else { return }
                    Task { @MainActor in
                        await Task.yield()
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            Task { await completeSelection() }
                        }
                        .disabled(!selectionCountIsValid || isResolvingSelection)
                    }
                }
            }
            .navigationDestination(isPresented: $showingAllocation) {
                if let preparedPlan {
                    ChangeAllocationView(
                        transactionType: transactionType,
                        matchingDecoySompi: matchingDecoySompi,
                        availableChangeSompi: preparedPlan.availableChangeSompi,
                        initialFeeSompi: preparedPlan.feeSompi,
                        outputs: $draftOutputs,
                        resolvePlan: resolvePlan
                    ) { resolvedOutputs, plan in
                        draftOutputs = resolvedOutputs
                        selectedOutputs = resolvedOutputs
                        completePlan(resolvedOutputs, plan)
                        dismiss()
                    }
                }
            }
            .alert("Change addresses", isPresented: Binding(
                get: { generationError != nil || selectionError != nil },
                set: {
                    if !$0 {
                        generationError = nil
                        selectionError = nil
                    }
                }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(generationError ?? selectionError ?? "Unknown error")
            }
            .confirmationDialog(
                "Change address freshness",
                isPresented: Binding(
                    get: { freshnessWarning != nil },
                    set: { if !$0 { freshnessWarning = nil } }
                )
            ) {
                Button("Continue Anyway", role: .destructive) {
                    Task {
                        freshnessWarning = nil
                        if warnedOutputIDs == draftOutputs.map(\.id) {
                            await continueWithSelectedAddresses()
                        } else {
                            await completeSelection()
                        }
                    }
                }
                Button("Choose Different Addresses", role: .cancel) {}
            } message: {
                Text(freshnessWarning ?? "")
            }
        }
    }

    @ViewBuilder
    private func addressRows(_ profile: WalletProfile) -> some View {
        ForEach(profile.changeAddresses.indices, id: \.self) { index in
            let address = profile.changeAddresses[index]
            ChangeAddressSelectionRow(
                index: index,
                address: address,
                isSelected: draftOutputs.contains { $0.addressIndex == index },
                isTracked: notificationSettings.isTracking(address: address, network: profile.network),
                isLocallyUsed: walletStore.isChangeAddressLocallyUsed(address, profileID: profileID),
                allowsUnverifiedSelection: true
            ) {
                toggle(index: index, address: address)
            }
            .id(index)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
        }
    }

    private func generateButton(_ profile: WalletProfile) -> some View {
        Button {
            Task { await generateAddress(from: profile) }
        } label: {
            if isGenerating { ProgressView() }
            else { Label("Generate New Change Address", systemImage: "plus") }
        }
        .disabled(isGenerating)
    }

    private func toggle(index: Int, address: String) {
        guard !isResolvingSelection else { return }
        if transactionType == .standard {
            guard !draftOutputs.contains(where: { $0.addressIndex == index }) else {
                return
            }
            draftOutputs = [
                PlannedChangeOutput(
                    addressIndex: index,
                    address: address,
                    amountSompi: 0
                )
            ]
            return
        }

        if let selectedIndex = draftOutputs.firstIndex(where: { $0.addressIndex == index }) {
            draftOutputs.remove(at: selectedIndex)
            if transactionType == .decoy {
                for outputIndex in draftOutputs.indices {
                    draftOutputs[outputIndex].amountSompi = 0
                }
            }
            return
        }
        guard draftOutputs.count < maximumSelectionCount else {
            selectionError = maximumSelectionCount == 1
                ? "Standard Send uses one change address. Deselect it before choosing another."
                : "This transaction type uses no more than \(maximumSelectionCount) change addresses."
            return
        }
        draftOutputs.append(
            PlannedChangeOutput(addressIndex: index, address: address, amountSompi: 0)
        )
        if transactionType == .decoy {
            for outputIndex in draftOutputs.indices {
                draftOutputs[outputIndex].amountSompi = 0
            }
        }
    }

    @MainActor
    private func completeSelection() async {
        guard !isResolvingSelection else { return }
        isResolvingSelection = true
        let checkedOutputs = draftOutputs
        let warning = await changeAddressFreshnessWarning(
            for: checkedOutputs,
            profileID: profileID,
            walletStore: walletStore
        )
        isResolvingSelection = false
        guard checkedOutputs.map(\.id) == draftOutputs.map(\.id) else { return }
        if let warning {
            warnedOutputIDs = checkedOutputs.map(\.id)
            freshnessWarning = warning
            return
        }
        await continueWithSelectedAddresses()
    }

    @MainActor
    private func continueWithSelectedAddresses() async {
        switch transactionType {
        case .standard:
            selectedOutputs = draftOutputs
            completeStandardSelection(draftOutputs)
            dismiss()
        case .privacyFocused:
            await completePrivacySelection()
        case .decoy:
            await prepareDecoySelection()
        }
    }

    @MainActor
    private func prepareDecoySelection() async {
        guard !isResolvingSelection else { return }
        isResolvingSelection = true
        defer { isResolvingSelection = false }
        do {
            let resolved = try await resolvePlan(draftOutputs)
            draftOutputs = resolved.outputs
            preparedPlan = resolved.plan
            showingAllocation = true
        } catch {
            selectionError = error.localizedDescription
        }
    }

    @MainActor
    private func completePrivacySelection() async {
        guard !isResolvingSelection else { return }
        isResolvingSelection = true
        defer { isResolvingSelection = false }
        do {
            let prepared = try await preparePrivacyPlan(draftOutputs)
            draftOutputs = prepared.outputs
            preparedPlan = prepared.plan
            showingAllocation = true
        } catch {
            selectionError = error.localizedDescription
        }
    }

    private func generateAddress(from profile: WalletProfile) async {
        isGenerating = true
        defer { isGenerating = false }
        do {
            var updated = profile
            let derived = try await engine.extendAddresses(
                for: updated,
                receiveCount: 0,
                changeCount: 1
            )
            updated.receiveAddresses = derived.receiveAddresses
            updated.changeAddresses = derived.changeAddresses
            walletStore.update(updated)
        } catch {
            generationError = error.localizedDescription
        }
    }
}

private struct ChangeAllocationView: View {
    let transactionType: SendTransactionType
    let matchingDecoySompi: UInt64?
    @Binding var outputs: [PlannedChangeOutput]
    let resolvePlan: ([PlannedChangeOutput]) async throws -> (
        outputs: [PlannedChangeOutput],
        plan: ChangeFeePlan
    )
    let complete: ([PlannedChangeOutput], ChangeFeePlan) -> Void

    @EnvironmentObject private var priceService: PriceService
    @EnvironmentObject private var preferences: AppPreferences

    @State private var availableChangeSompi: UInt64
    @State private var resolvedFeeSompi: UInt64?
    @State private var allocationError: String?
    @State private var isResolvingFee = false
    @State private var amountTexts: [String]
    private let minimumOutputSompi: UInt64 = 66_900

    init(
        transactionType: SendTransactionType,
        matchingDecoySompi: UInt64?,
        availableChangeSompi: UInt64,
        initialFeeSompi: UInt64,
        outputs: Binding<[PlannedChangeOutput]>,
        resolvePlan: @escaping ([PlannedChangeOutput]) async throws -> (
            outputs: [PlannedChangeOutput],
            plan: ChangeFeePlan
        ),
        complete: @escaping ([PlannedChangeOutput], ChangeFeePlan) -> Void
    ) {
        self.transactionType = transactionType
        self.matchingDecoySompi = matchingDecoySompi
        _availableChangeSompi = State(initialValue: availableChangeSompi)
        _resolvedFeeSompi = State(initialValue: initialFeeSompi)
        _outputs = outputs
        self.resolvePlan = resolvePlan
        self.complete = complete
        _amountTexts = State(
            initialValue: outputs.wrappedValue.map {
                Self.formatAmountForField($0.amountSompi)
            }
        )
    }

    var body: some View {
        List {
            Section {
                ForEach(outputs.indices, id: \.self) { index in
                    allocationOutputCard(outputs[index], index: index)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 5, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                VStack(spacing: 0) {
                    valueRow("Available", value: formatKas(availableChangeSompi))
                    summaryDivider
                    valueRow("Fee", value: resolvedFeeSompi.map(formatKas) ?? "—")
                    summaryDivider
                    valueRow("Allocated", value: allocatedSompi.map(formatKas) ?? "Invalid")
                    summaryDivider
                    valueRow(
                        "Remaining",
                        value: remainingText,
                        valueColor: isValidAllocation ? .secondary : .red
                    )
                }
                .padding(.horizontal, 14)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.025))
                        }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.primary.opacity(0.045), lineWidth: 1)
                }
                .listRowInsets(EdgeInsets(top: 16, leading: 0, bottom: 5, trailing: 0))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }

            Section {
                Button("Balanced Split") {
                    Task { await balanceOutputs() }
                }
                .disabled(availableChangeSompi == 0 || isResolvingFee)
                Button("Reset", role: .destructive) { resetAmounts() }
                    .disabled(isResolvingFee)
            }
        }
        .contentMargins(.top, 8, for: .scrollContent)
        .navigationTitle("Change Allocation")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("Change Allocation")
                        .font(.headline)

                    Text(transactionType.shortTitle)
                        .font(.caption)
                        .fontWeight(.regular)
                        .foregroundStyle(.secondary)
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    Task { await finish() }
                }
                .disabled(!canFinish || isResolvingFee)
            }
        }
        .alert("Allocation", isPresented: Binding(
            get: { allocationError != nil },
            set: { if !$0 { allocationError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(allocationError ?? "Unknown error")
        }
    }

    private func allocationOutputCard(
        _ output: PlannedChangeOutput,
        index: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top) {
                    changeOutputTitleView(index: index)
                        .fixedSize(horizontal: true, vertical: false)

                    Spacer(minLength: 8)

                    outputAmountDetails(output, index: index, alignment: .trailing)
                        .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 6) {
                    changeOutputTitleView(index: index)
                    outputAmountDetails(output, index: index, alignment: .leading)
                }
            }

            Text(output.address)
                .font(.body.monospaced())
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(
                    Color(.tertiarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.primary.opacity(0.07), lineWidth: 1)
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 15, style: .continuous)
        )
    }

    private func changeOutputTitleView(index: Int) -> some View {
        Text(changeOutputTitle(index: index, count: outputs.count))
            .font(.title3.weight(.semibold))
    }

    private func outputAmountDetails(
        _ output: PlannedChangeOutput,
        index: Int,
        alignment: HorizontalAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if transactionType == .decoy && index == 0 {
                    Text(KasAmountFormat.transaction(output.amountSompi))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .accessibilityLabel("Decoy amount matches destination amount")
                } else {
                    TextField("0", text: amountBinding(at: index))
                        .keyboardType(.decimalPad)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(
                            width: amountFieldWidth(at: index),
                            alignment: .trailing
                        )
                }

                Text(preferences.network.currencySymbol)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

            if let usdValue = formatUSD(output.amountSompi) {
                Text(usdValue)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func changeOutputTitle(index: Int, count: Int) -> String {
        let title = count == 1 ? "Change" : "Change \(index + 1)"
        return transactionType == .decoy && index == 0
            ? "\(title) (Decoy)"
            : title
    }

    private func valueRow(
        _ title: String,
        value: String,
        valueColor: Color = .secondary
    ) -> some View {
        HStack {
            Text(title)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.body.monospacedDigit())
                .foregroundStyle(valueColor)
        }
        .padding(.vertical, 12)
    }

    private var summaryDivider: some View {
        Divider()
            .overlay(Color.primary.opacity(0.04))
    }

    private var allocatedSompi: UInt64? {
        outputs.reduce(into: UInt64?.some(0)) { total, output in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(output.amountSompi)
            total = addition.overflow ? nil : addition.partialValue
        }
    }

    private var isValidAllocation: Bool {
        guard availableChangeSompi > 0,
              (transactionType == .decoy
                ? outputs.count == 4
                : (2...ChangeOutputPlanner.maximumOutputCount).contains(outputs.count)),
              outputs.count <= ChangeOutputPlanner.maximumOutputCount,
              let allocatedSompi,
              allocatedSompi == availableChangeSompi
        else { return false }
        guard outputs.allSatisfy({ $0.amountSompi >= minimumOutputSompi }) else {
            return false
        }
        if transactionType == .decoy {
            guard let matchingDecoySompi,
                  outputs[0].amountSompi == matchingDecoySompi else { return false }
            return outputs.filter { $0.amountSompi == matchingDecoySompi }.count == 1
        }
        return true
    }

    private var canFinish: Bool {
        return isValidAllocation
    }

    private var remainingText: String {
        guard let allocatedSompi else { return "Invalid" }
        if allocatedSompi > availableChangeSompi {
            return "−\(formatKas(allocatedSompi - availableChangeSompi))"
        }
        return formatKas(availableChangeSompi - allocatedSompi)
    }

    private func amountBinding(at index: Int) -> Binding<String> {
        Binding(
            get: {
                amountTexts.indices.contains(index) ? amountTexts[index] : ""
            },
            set: { text in
                guard amountTexts.indices.contains(index),
                      outputs.indices.contains(index) else { return }
                amountTexts[index] = text
                outputs[index].amountSompi = parseAmount(text) ?? 0
                resolvedFeeSompi = nil
            }
        )
    }

    private func amountFieldWidth(at index: Int) -> CGFloat {
        let text = amountTexts.indices.contains(index) ? amountTexts[index] : ""
        let characterCount = max(text.count, 1)
        return min(max(CGFloat(characterCount) * 10.5 + 6, 24), 230)
    }

    private func resetAmounts() {
        resolvedFeeSompi = nil
        for index in outputs.indices where transactionType != .decoy || index != 0 {
            outputs[index].amountSompi = 0
            if amountTexts.indices.contains(index) {
                amountTexts[index] = ""
            }
        }
    }

    @MainActor
    private func balanceOutputs() async {
        guard !isResolvingFee else { return }
        isResolvingFee = true
        defer { isResolvingFee = false }
        do {
            let split: [PlannedChangeOutput]
            if transactionType == .decoy {
                split = outputs.enumerated().map { index, output in
                    var updated = output
                    if index != 0 { updated.amountSompi = 0 }
                    return updated
                }
            } else {
                split = try ChangeOutputPlanner.autoSplit(
                    availableChangeSompi: availableChangeSompi,
                    selectedOutputs: outputs,
                    minimumOutputSompi: minimumOutputSompi
                )
            }
            let resolved = try await resolvePlan(split)
            updateAllocation(from: resolved)
        } catch {
            allocationError = error.localizedDescription
        }
    }

    @MainActor
    private func finish() async {
        guard !isResolvingFee else { return }
        isResolvingFee = true
        defer { isResolvingFee = false }
        do {
            let resolved = try await resolvePlan(outputs)
            guard resolved.outputs == outputs,
                  resolved.plan.availableChangeSompi == availableChangeSompi else {
                updateAllocation(from: resolved)
                allocationError = "The fee was refreshed and the available change changed. Review the updated amounts, then tap Done again."
                return
            }
            complete(resolved.outputs, resolved.plan)
        } catch {
            allocationError = error.localizedDescription
        }
    }

    private func updateAllocation(
        from resolved: (outputs: [PlannedChangeOutput], plan: ChangeFeePlan)
    ) {
        outputs = resolved.outputs
        amountTexts = resolved.outputs.map {
            Self.formatAmountForField($0.amountSompi)
        }
        availableChangeSompi = resolved.plan.availableChangeSompi
        resolvedFeeSompi = resolved.plan.feeSompi
    }

    private static func formatAmountForField(_ sompi: UInt64) -> String {
        KasAmountFormat.input(sompi)
    }

    private func parseAmount(_ text: String) -> UInt64? {
        KasAmountFormat.parse(text)
    }

    private func formatKas(_ sompi: UInt64) -> String {
        KasAmountFormat.transaction(sompi) + " " + (preferences.network.currencySymbol)
    }

    private func formatUSD(_ sompi: UInt64) -> String? {
        guard let price = priceService.price(for: .usd),
              price.isFinite,
              price > 0 else { return nil }

        let kas = Double(sompi) / 100_000_000
        return (kas * price).formatted(
            .currency(code: "USD")
                .precision(.fractionLength(2))
        )
    }

    private func formatPlainKas(_ sompi: UInt64) -> String {
        KasAmountFormat.input(sompi)
    }
}

struct ChangeAddressSelectionRow: View {
    let index: Int
    let address: String
    let isSelected: Bool
    let isTracked: Bool
    let isLocallyUsed: Bool
    let allowsUnverifiedSelection: Bool
    let select: () -> Void
    @ObservedObject private var usageChecker = AddressUsageChecker.shared
    @State private var status: AddressUsageStatus = .checking
    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        Button(action: select) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Change Address #\(index + 1)")
                        .foregroundStyle(.primary)
                    Text(address)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                HStack(spacing: 6) {
                    if isTracked {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.light))
                            .foregroundStyle(accentColor)
                            .accessibilityLabel("Address tracking enabled")
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { _ in statusView }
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
                        isSelected
                            ? accentColor.opacity(0.78)
                            : Color.primary.opacity(0.03),
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!allowsUnverifiedSelection && (status == .checking || status == .unavailable))
        .task(id: address) {
            guard !isLocallyUsed else {
                status = .used
                return
            }
            do {
                status = try await AddressUsageChecker.shared.status(for: address)
            } catch {
                status = .unavailable
            }
        }
    }

    @ViewBuilder private var statusView: some View {
        switch isLocallyUsed ? .used : (usageChecker.cachedStatus(for: address) ?? status) {
        case .checking: ProgressView().controlSize(.mini)
        case .fresh:
            if usageChecker.cachedStatus(for: address) == .fresh {
                Text("Fresh").foregroundStyle(.green)
            } else {
                Text("Check Status").foregroundStyle(.secondary)
            }
        case .used: Text("Used").foregroundStyle(.orange)
        case .unavailable: Text("Unavailable").foregroundStyle(.secondary)
        }
    }
}

private enum SendFeeChoice: String, CaseIterable, Identifiable {
    case normal
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal:
            return "Normal"
        case .custom:
            return "Custom"
        }
    }

    var detail: String {
        switch self {
        case .normal:
            return "Balanced network fee for typical transactions."
        case .custom:
            return "Enter a custom fee."
        }
    }
}
