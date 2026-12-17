import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

enum AddressQRCodeRendering {
    static func image(for payload: String) -> CIImage? {
        guard !payload.isEmpty else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(payload.utf8)
        generator.correctionLevel = "M"
        return generator.outputImage
    }
}

enum AddressQRSwipe {
    static func destination(from index: Int, count: Int, horizontal: CGFloat, vertical: CGFloat) -> Int? {
        guard count > 0, abs(horizontal) >= 40, abs(horizontal) > abs(vertical) * 1.3 else { return nil }
        let target = index + (horizontal < 0 ? 1 : -1)
        return (0..<count).contains(target) ? target : nil
    }
}

enum AddressUsageStatus: Equatable, Sendable {
    case checking
    case fresh
    case used
    case unavailable
}

private struct AddressTransactionCountResponse: Decodable {
    let total: Int
}

private enum AddressUsageError: Error {
    case invalidAddress
    case invalidResponse
    case invalidTransactionCount
}

actor AddressUsageChecker {
    static let shared = AddressUsageChecker()

    private struct CacheEntry {
        let status: AddressUsageStatus
        let checkedAt: Date
    }

    private let freshCacheLifetime: TimeInterval = 30
    private var cachedStatuses: [String: CacheEntry] = [:]
    private var inFlight: [String: Task<AddressUsageStatus, Error>] = [:]
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    func status(
        for address: String,
        forceRefresh: Bool = false
    ) async throws -> AddressUsageStatus {
        if !forceRefresh, let cachedEntry = cachedStatuses[address] {
            if cachedEntry.status == .used
                || Date().timeIntervalSince(cachedEntry.checkedAt) < freshCacheLifetime {
                return cachedEntry.status
            }
        }

        if let pending = inFlight[address] {
            return try await pending.value
        }

        let session = session
        let pending = Task<AddressUsageStatus, Error> {
            let apiBase: String
            if address.hasPrefix("kaspa:") {
                apiBase = "https://api.kaspa.org"
            } else if address.hasPrefix("kaspatest:") {
                apiBase = "https://api-tn10.kaspa.org"
            } else {
                throw AddressUsageError.invalidAddress
            }

            let url = URL(string: apiBase)!
                .appending(path: "addresses")
                .appending(path: address)
                .appending(path: "transactions-count")

            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.cachePolicy = .reloadIgnoringLocalCacheData

            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200...299).contains(httpResponse.statusCode) else {
                throw AddressUsageError.invalidResponse
            }

            let result = try JSONDecoder().decode(AddressTransactionCountResponse.self, from: data)
            guard result.total >= 0 else {
                throw AddressUsageError.invalidTransactionCount
            }

            let status: AddressUsageStatus = result.total == 0 ? .fresh : .used
            return status
        }
        inFlight[address] = pending
        defer { inFlight.removeValue(forKey: address) }
        let status = try await pending.value
        cachedStatuses[address] = CacheEntry(status: status, checkedAt: Date())
        return status
    }
}

/// Select the first historical gap, never the highest derived or last viewed index.
@MainActor
enum FreshReceiveAddressSelection {
    static func index(in addresses: [String], cachedIndex: Int?,
                      isLocallyUsed: (String) -> Bool,
                      verifyCached: (String) async throws -> Bool,
                      fetchActive: ([String]) async throws -> Set<String>) async throws -> Int? {
        try Task.checkCancellation()
        guard !addresses.isEmpty else { return nil }
        if let cachedIndex, addresses.indices.contains(cachedIndex),
           !isLocallyUsed(addresses[cachedIndex]),
           try await verifyCached(addresses[cachedIndex]) {
            try Task.checkCancellation()
            return cachedIndex
        }
        let active = Set(try await fetchActive(addresses).map { $0.lowercased() })
        try Task.checkCancellation()
        return addresses.firstIndex { !active.contains($0.lowercased()) && !isLocallyUsed($0) }
    }
}

private enum AddressChain: String, CaseIterable, Identifiable {
    case receive = "Receive"
    case change = "Change"

    var id: String { rawValue }
}

struct ReceiveView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var copyFeedbackCenter: CopyFeedbackCenter
    @EnvironmentObject private var notificationSettings: NotificationSettings

    let profile: WalletProfile

    @State private var isGeneratingAddress = false
    @State private var addressErrorMessage: String?
    @State private var addressErrorTitle = "Unable to Generate Address"
    @State private var selectedAddressIndex = 0
    @State private var addressUsageStatus: AddressUsageStatus = .checking
    @State private var addressWasManuallySelected = false
    @State private var addressChain: AddressChain = .receive
    @State private var showingChangeAddressWarning = false
    @State private var showingAddressPicker = false
    @State private var freshAddressSelectionID: UUID?

    private let context = CIContext()

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 6) {
                    Text(balanceText)
                        .font(.system(size: 36, weight: .regular, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .allowsTightening(true)
                    Text("Available balance")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Text("\(addressChain.rawValue) Address #\(selectedAddressIndex + 1)")
                            .foregroundStyle(.secondary)

                        if preferences.addressStatusDisplayMode.isEnabled {
                            addressUsageLabel(
                                showsText: preferences.addressStatusDisplayMode == .iconAndText
                            )
                        }

                    }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .center)

                    HStack(spacing: 8) {
                        Button {
                            selectAddress(at: selectedAddressIndex - 1)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.title2.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(SubtlePressButtonStyle())
                        .disabled(selectedAddressIndex == 0)
                        .opacity(selectedAddressIndex == 0 ? 0.25 : 1)
                        .accessibilityLabel("Previous address")

                        if let image = qrImage {
                            Image(uiImage: image)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .padding(0)
                                .background(Color.white)
                                .padding(10)
                                .background {
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(
                                            colorScheme == .dark
                                                ? Color(red: 0.035, green: 0.05, blue: 0.055)
                                                : Color(red: 0.965, green: 0.97, blue: 0.975)
                                        )
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .stroke(
                                                    Color(red: 0.20, green: 0.62, blue: 0.57),
                                                    lineWidth: 2.5
                                                )
                                        }
                                        .shadow(
                                            color: colorScheme == .dark
                                                ? .clear
                                                : .black.opacity(0.025),
                                            radius: 5,
                                            y: 2
                                        )
                                }
                                .frame(maxWidth: 304)
                                .id(currentAddress)
                                .transition(.opacity)
                                .contentShape(Rectangle())
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 20)
                                        .onEnded { value in
                                            if let target = AddressQRSwipe.destination(
                                                from: selectedAddressIndex, count: currentAddresses.count,
                                                horizontal: value.translation.width, vertical: value.translation.height
                                            ) {
                                                selectAddress(at: target)
                                            }
                                        }
                                )
                                .accessibilityLabel("\(addressChain.rawValue) address QR code")
                                .accessibilityHint("Swipe left or right to change address")
                        }

                        Button {
                            selectAddress(at: selectedAddressIndex + 1)
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.title2.weight(.semibold))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(SubtlePressButtonStyle())
                        .disabled(selectedAddressIndex >= currentAddresses.count - 1)
                        .opacity(
                            selectedAddressIndex >= currentAddresses.count - 1
                                ? 0.25
                                : 1
                        )
                        .accessibilityLabel("Next address")
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        copyCurrentAddress()
                    } label: {
                        Text(currentAddress)
                            .font(.body.monospaced())
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .accessibilityHint("Copies the full receive address")
                    .modifier(AppAddressBubble())

                    Toggle("Track Address Activity", isOn: Binding(
                        get: {
                            notificationSettings.isTracking(address: currentAddress, network: activeProfile.network)
                        },
                        set: { enabled in
                            notificationSettings.setTracking(enabled, address: currentAddress,
                                profile: activeProfile,
                                label: "\(addressChain.rawValue) \(selectedAddressIndex + 1)")
                            if let error = notificationSettings.storageError {
                                addressErrorTitle = "Unable to Save Tracking"
                                addressErrorMessage = error
                            }
                        }
                    ))
                    .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                    .padding(.horizontal, 16)
                    .disabled(currentAddress.isEmpty)
                }

                if needsMoreDerivedAddresses {
                    Button {
                        addressWasManuallySelected = true
                        Task {
                            await generateNextAddress()
                        }
                    } label: {
                        Label(
                            isGeneratingAddress ? "Generating Address…" : "Generate New Address",
                            systemImage: isGeneratingAddress
                                ? "arrow.triangle.2.circlepath"
                                : "plus.circle"
                        )
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .foregroundStyle(.tint)
                            .frame(minHeight: 44)
                            .padding(.horizontal, 16)
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .disabled(isGeneratingAddress)
                }

            }
            .padding()
        }
        .scrollDisabled(true)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Menu {
                    Picker("Address Type", selection: $addressChain) {
                        ForEach(AddressChain.allCases) { chain in
                            Text(chain.rawValue).tag(chain)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(addressChain.rawValue)
                            .font(.headline)
                        Image(systemName: "chevron.down")
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddressPicker = true
                } label: {
                    Image(systemName: "list.bullet")
                }
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                .accessibilityLabel(
                    "Browse \(addressChain.rawValue.lowercased()) addresses"
                )
            }
        }
        .task {
            engine.startIfNeeded()
        }
        .task(id: addressUsageTaskID) {
            guard preferences.addressStatusDisplayMode.isEnabled else { return }
            await checkAddressUsage(currentAddress)
        }
        .task(id: oldestFreshAddressTaskID) {
            guard addressChain == .receive else { return }
            await selectOldestFreshAddress()
        }
        .onAppear {
            addressWasManuallySelected = false
            selectInitialAddress()
        }
        .onChange(of: addressChain) { _, _ in
            addressWasManuallySelected = false
            selectInitialAddress()
        }
        .onDisappear {
            persistSelectedAddressIndex()
        }
        .sheet(isPresented: $showingAddressPicker) {
            AddressNavigationPickerView(
                profileID: profile.id,
                network: activeProfile.network,
                showsAddressStatus: preferences.addressStatusDisplayMode.isEnabled,
                chain: addressChain,
                addresses: currentAddresses,
                selectedIndex: $selectedAddressIndex
            ) { index in
                addressWasManuallySelected = true
                selectedAddressIndex = index
                persistSelectedAddressIndex()
            }
            .environmentObject(walletStore)
            .scrollDisabled(false)
        }
        .alert(
            addressErrorTitle,
            isPresented: Binding(
                get: { addressErrorMessage != nil },
                set: { if !$0 { addressErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                addressErrorMessage = nil
            }
        } message: {
            Text(addressErrorMessage ?? "")
        }
        .alert("Change Address Copied", isPresented: $showingChangeAddressWarning) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Do not use change addresses as receive addresses. Use an address from the Receive view when requesting funds.")
        }
    }

    private var activeProfile: WalletProfile {
        walletStore.profiles.first(where: { $0.id == profile.id }) ?? profile
    }

    private var currentAddresses: [String] {
        addressChain == .receive
            ? activeProfile.receiveAddresses
            : activeProfile.changeAddresses
    }

    private var currentAddress: String {
        guard !currentAddresses.isEmpty else { return "" }

        let safeIndex = min(
            max(0, selectedAddressIndex),
            currentAddresses.count - 1
        )

        return currentAddresses[safeIndex]
    }

    private var needsMoreDerivedAddresses: Bool {
        guard !currentAddresses.isEmpty else { return true }
        if addressChain == .receive {
            return max(activeProfile.nextReceiveIndex, selectedAddressIndex) + 1
                >= currentAddresses.count
        }
        return selectedAddressIndex + 1 >= currentAddresses.count
    }

    private var addressUsageTaskID: String {
        "\(preferences.addressStatusDisplayMode.rawValue):\(currentAddress)"
    }

    private var oldestFreshAddressTaskID: String {
        "\(profile.id.uuidString):\(addressChain.rawValue):\(currentAddresses.count):\(preferences.openToFreshAddress)"
    }

    @ViewBuilder
    private func addressUsageLabel(showsText: Bool) -> some View {
        switch addressUsageStatus {
        case .checking:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                if showsText {
                    Text("Checking…")
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("Checking address usage")
        case .fresh:
            Button {
                Task {
                    await checkAddressUsage(currentAddress, forceRefresh: true)
                }
            } label: {
                if showsText {
                    Label("Fresh Address", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Fresh address")
            .accessibilityHint("Checks this address again")
        case .used:
            Button {
                Task {
                    await checkAddressUsage(currentAddress, forceRefresh: true)
                }
            } label: {
                if showsText {
                    Label("Used Address", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Used address")
            .accessibilityHint("Checks this address again")
        case .unavailable:
            Group {
                if showsText {
                    Label("Status Unavailable", systemImage: "questionmark.circle.fill")
                } else {
                    Image(systemName: "questionmark.circle.fill")
                }
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("Address usage status unavailable")
        }
    }

    private func persistSelectedAddressIndex(addressCount: Int? = nil) {
        if addressChain == .receive {
            walletStore.setLastViewedReceiveIndex(
                selectedAddressIndex,
                for: profile.id,
                addressCount: addressCount ?? currentAddresses.count
            )
        } else {
            walletStore.setLastViewedChangeIndex(
                selectedAddressIndex,
                for: profile.id,
                addressCount: addressCount ?? currentAddresses.count
            )
        }
    }

    private var balanceText: String {
        let symbol = preferences.network.currencySymbol
        guard let balance = syncService.snapshot?.balance.totalKas else { return "— \(symbol)" }
        return KasBalanceFormatter.string(
            from: balance,
            decimalPlaces: preferences.kasBalanceDecimalPlaces
        ) + " \(symbol)"
    }

    private var qrImage: UIImage? {
        guard !currentAddress.isEmpty else { return nil }
        guard let outputImage = AddressQRCodeRendering.image(for: currentAddress) else { return nil }
        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private func selectAddress(at index: Int) {
        guard currentAddresses.indices.contains(index) else { return }
        addressWasManuallySelected = true
        withAnimation(.easeInOut(duration: 0.22)) {
            selectedAddressIndex = index
        }
        persistSelectedAddressIndex()
    }

    private func generateNextAddress() async {
        guard !isGeneratingAddress else { return }

        isGeneratingAddress = true
        addressErrorTitle = "Unable to Generate Address"
        addressErrorMessage = nil
        defer { isGeneratingAddress = false }

        do {
            var updated = activeProfile
            let targetIndex: Int
            if addressChain == .receive {
                targetIndex = max(updated.nextReceiveIndex, selectedAddressIndex) + 1
            } else {
                targetIndex = max(selectedAddressIndex + 1, updated.changeAddresses.count)
            }

            if addressChain == .receive && targetIndex >= updated.receiveAddresses.count {
                let derived = try await engine.extendAddresses(
                    for: updated,
                    receiveCount: targetIndex - updated.receiveAddresses.count + 1,
                    changeCount: 0
                )
                updated.receiveAddresses = derived.receiveAddresses
                updated.changeAddresses = derived.changeAddresses
            } else if addressChain == .change && targetIndex >= updated.changeAddresses.count {
                let derived = try await engine.extendAddresses(
                    for: updated,
                    receiveCount: 0,
                    changeCount: targetIndex - updated.changeAddresses.count + 1
                )
                updated.receiveAddresses = derived.receiveAddresses
                updated.changeAddresses = derived.changeAddresses
            }

            if addressChain == .receive {
                updated.nextReceiveIndex = targetIndex
            }
            walletStore.update(updated)

            withAnimation(.easeInOut(duration: 0.22)) {
                selectedAddressIndex = targetIndex
            }
            persistSelectedAddressIndex(
                addressCount: addressChain == .receive
                    ? updated.receiveAddresses.count
                    : updated.changeAddresses.count
            )
        } catch {
            addressErrorMessage = error.localizedDescription
        }
    }

    private func copyCurrentAddress() {
        guard !currentAddress.isEmpty else { return }
        PrivatePasteboard.copy(currentAddress)
        copyFeedbackCenter.showCopied(currentAddress)
        if addressChain == .change {
            showingChangeAddressWarning = true
        }
    }

    @MainActor
    private func selectOldestFreshAddress(forceRefresh: Bool = false) async {
        let addresses = activeProfile.receiveAddresses
        guard preferences.openToFreshAddress, addressChain == .receive,
              !addressWasManuallySelected, !addresses.isEmpty else { return }

        let selectionID = UUID()
        freshAddressSelectionID = selectionID
        defer {
            if freshAddressSelectionID == selectionID { freshAddressSelectionID = nil }
        }
        do {
            let network = activeProfile.network
            let earliestFreshIndex = try await FreshReceiveAddressSelection.index(
                in: addresses,
                cachedIndex: forceRefresh ? nil : activeProfile.earliestFreshReceiveIndex,
                isLocallyUsed: { walletStore.isReceiveAddressLocallyUsed($0, profileID: profile.id) },
                verifyCached: { try await AddressUsageChecker.shared.status(for: $0) == .fresh },
                fetchActive: { addresses in
                    if network == KaspaNetwork.testnet10.rawValue {
                        return try await Testnet10AddressActivityClient().activeAddresses(in: addresses)
                    }
                    return try await TransactionHistoryClient().activeAddresses(in: addresses)
                }
            )
            try Task.checkCancellation()
            guard preferences.openToFreshAddress, addressChain == .receive, !addressWasManuallySelected,
                  freshAddressSelectionID == selectionID else { return }
            guard let earliestFreshIndex else {
                addressUsageStatus = .used
                return
            }

            if activeProfile.earliestFreshReceiveIndex != earliestFreshIndex {
                var updatedProfile = activeProfile
                updatedProfile.earliestFreshReceiveIndex = earliestFreshIndex
                guard walletStore.update(updatedProfile) else {
                    addressErrorTitle = "Unable to Save Address"
                    addressErrorMessage = "KasSigner couldn't save the fresh receive-address choice. Your current address was kept. Please try again."
                    return
                }
            }
            selectedAddressIndex = earliestFreshIndex
            persistSelectedAddressIndex()
            addressUsageStatus = .fresh
        } catch is CancellationError {
            return
        } catch {
            // An unavailable indexer cannot establish freshness. Keep the last choice.
            guard preferences.openToFreshAddress, addressChain == .receive, !addressWasManuallySelected,
                  freshAddressSelectionID == selectionID else { return }
            addressUsageStatus = .unavailable
        }
    }

    @MainActor
    private func checkAddressUsage(
        _ address: String,
        forceRefresh: Bool = false
    ) async {
        guard preferences.addressStatusDisplayMode.isEnabled, !address.isEmpty else {
            addressUsageStatus = .unavailable
            return
        }

        let isLocallyUsed = addressChain == .change
            ? walletStore.isChangeAddressLocallyUsed(address, profileID: profile.id)
            : walletStore.isReceiveAddressLocallyUsed(address, profileID: profile.id)
        if isLocallyUsed {
            addressUsageStatus = .used
            return
        }

        addressUsageStatus = .checking

        do {
            if !forceRefresh {
                try await Task.sleep(for: .milliseconds(200))
            }
            let status = try await AddressUsageChecker.shared.status(
                for: address,
                forceRefresh: forceRefresh
            )
            try Task.checkCancellation()
            guard address == currentAddress else { return }
            addressUsageStatus = status
            if preferences.openToFreshAddress, addressChain == .receive,
               !addressWasManuallySelected,
               freshAddressSelectionID == nil,
               status == .used {
                await selectOldestFreshAddress(forceRefresh: true)
            }
        } catch is CancellationError {
            return
        } catch {
            guard address == currentAddress else { return }
            addressUsageStatus = .unavailable
        }
    }

    private func selectInitialAddress() {
        let addresses = currentAddresses
        guard !addresses.isEmpty else {
            selectedAddressIndex = 0
            return
        }

        let preferredIndex: Int
        if addressChain == .receive {
            if !preferences.openToFreshAddress {
                preferredIndex = walletStore.lastViewedReceiveIndex(for: profile.id, addressCount: addresses.count)
            } else if let cachedIndex = activeProfile.earliestFreshReceiveIndex,
               addresses.indices.contains(cachedIndex),
               !walletStore.isReceiveAddressLocallyUsed(addresses[cachedIndex], profileID: profile.id) {
                preferredIndex = cachedIndex
            } else {
                preferredIndex = addresses.firstIndex {
                    !walletStore.isReceiveAddressLocallyUsed($0, profileID: profile.id)
                } ?? 0
            }
        } else {
            preferredIndex = max(
                activeProfile.nextChangeIndex,
                walletStore.lastViewedChangeIndex(
                    for: profile.id,
                    addressCount: addresses.count
                )
            )
        }
        selectedAddressIndex = min(max(0, preferredIndex), addresses.count - 1)
    }

}

private struct AddressNavigationPickerView: View {
    @EnvironmentObject private var notificationSettings: NotificationSettings
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletStore: WalletStore

    let profileID: UUID
    let network: String
    let showsAddressStatus: Bool
    let chain: AddressChain
    let addresses: [String]
    @Binding var selectedIndex: Int
    let select: (Int) -> Void

    @State private var historicallyActive: Set<String>?
    @State private var activityLookupFailed = false

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(addresses.enumerated()), id: \.offset) { index, address in
                    AddressNavigationSelectionRow(
                        chain: chain,
                        index: index,
                        address: address,
                        isSelected: index == selectedIndex,
                        isTracked: notificationSettings.isTracking(address: address, network: network),
                        showsAddressStatus: showsAddressStatus,
                        status: status(for: address)
                    ) {
                        select(index)
                        dismiss()
                    }
                    .listRowInsets(
                        EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0)
                    )
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                }
            }
            .navigationTitle("\(chain.rawValue) Address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task(id: addresses.count) {
                guard showsAddressStatus else { return }
                do {
                    if addresses.first?.hasPrefix("kaspatest:") == true {
                        historicallyActive = try await Testnet10AddressActivityClient()
                            .activeAddresses(in: addresses)
                    } else {
                        historicallyActive = try await TransactionHistoryClient()
                            .activeAddresses(in: addresses)
                    }
                    activityLookupFailed = false
                } catch is CancellationError {
                    return
                } catch {
                    activityLookupFailed = true
                }
            }
        }
    }

    private func status(for address: String) -> AddressUsageStatus {
        let locallyUsed = chain == .receive
            ? walletStore.isReceiveAddressLocallyUsed(address, profileID: profileID)
            : walletStore.isChangeAddressLocallyUsed(address, profileID: profileID)
        if locallyUsed { return .used }
        if activityLookupFailed { return .unavailable }
        guard let historicallyActive else { return .checking }
        return historicallyActive.contains(address.lowercased()) ? .used : .fresh
    }
}

private struct AddressNavigationSelectionRow: View {
    let chain: AddressChain
    let index: Int
    let address: String
    let isSelected: Bool
    let isTracked: Bool
    let showsAddressStatus: Bool
    let status: AddressUsageStatus
    let select: () -> Void

    private let accentColor = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        Button(action: select) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(chain.rawValue) Address #\(index + 1)")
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
                    if showsAddressStatus {
                        statusView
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
                        isSelected
                            ? accentColor.opacity(0.78)
                            : Color.primary.opacity(0.03),
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var statusView: some View {
        switch status {
        case .checking: ProgressView().controlSize(.mini)
        case .fresh: Text("Fresh").foregroundStyle(.green)
        case .used: Text("Used").foregroundStyle(.orange)
        case .unavailable: Text("Unavailable").foregroundStyle(.secondary)
        }
    }
}

struct SharedQRCodeView: View {
    let payload: String

    @Environment(\.colorScheme) private var colorScheme

    private let context = CIContext()
    private let filter = CIFilter.qrCodeGenerator()

    var body: some View {
        if let image = qrImage {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .padding(0)
                .background(Color.white)
                .padding(10)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            colorScheme == .dark
                                ? Color(red: 0.035, green: 0.05, blue: 0.055)
                                : Color(red: 0.965, green: 0.97, blue: 0.975)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(
                                    colorScheme == .dark
                                        ? Color(red: 0.33, green: 0.93, blue: 0.86)
                                        : Color(red: 0.18, green: 0.68, blue: 0.62),
                                    lineWidth: 2.5
                                )
                        }
                }
                .frame(maxWidth: 304)
        }
    }

    private var qrImage: UIImage? {
        guard !payload.isEmpty else { return nil }
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage else { return nil }
        let transformed = outputImage.transformed(
            by: CGAffineTransform(scaleX: 12, y: 12)
        )
        guard let cgImage = context.createCGImage(
            transformed,
            from: transformed.extent
        ) else {
            return nil
        }

        return UIImage(cgImage: cgImage)
    }
}
