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

enum AddressDetailsData {
    struct Decoded {
        let type: String
        let script: [UInt8]
    }

    struct Summary {
        let type: String?
        let balanceSompi: UInt64?
        let utxoCount: Int?
    }

    static func decode(_ address: String) -> Decoded? {
        guard address.count <= 120, address == address.lowercased() else { return nil }
        let parts = address.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, ["kaspa", "kaspatest"].contains(String(parts[0])) else { return nil }
        let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var values: [UInt8] = []
        for char in parts[1] {
            guard let value = alphabet.firstIndex(of: char) else { return nil }
            values.append(UInt8(value))
        }
        guard values.count >= 9 else { return nil }
        let generators: [UInt64] = [0x98f2bc8e61, 0x79b76d99e2, 0xf33e5fb3c4, 0xae2eabe2a8, 0x1e4f43e470]
        var checksum: UInt64 = 1
        for value in parts[0].utf8.map({ $0 & 31 }) + [0] + values {
            let top = checksum >> 35
            checksum = ((checksum & 0x07ffffffff) << 5) ^ UInt64(value)
            for bit in 0..<5 where top & (1 << bit) != 0 { checksum ^= generators[bit] }
        }
        guard checksum == 1 else { return nil }
        var accumulator = 0, bits = 0
        var bytes: [UInt8] = []
        for value in values.dropLast(8) {
            accumulator = ((accumulator << 5) | Int(value)) & 0xffff
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((accumulator >> bits) & 255))
            }
        }
        guard bits < 5, ((accumulator << (8 - bits)) & 255) == 0, let version = bytes.first else { return nil }
        let payload = Array(bytes.dropFirst())
        switch (version, payload.count) {
        case (0, 32): return Decoded(type: "P2PK · Schnorr", script: [0x20] + payload + [0xac])
        case (1, 33): return Decoded(type: "P2PK · ECDSA", script: [0x21] + payload + [0xab])
        case (8, 32): return Decoded(type: "P2SH", script: [0xaa, 0x20] + payload + [0x87])
        default: return nil
        }
    }

    static func summary(address: String, utxos: [WalletUTXO]?) -> Summary {
        guard let decoded = decode(address) else { return Summary(type: nil, balanceSompi: nil, utxoCount: nil) }
        guard let utxos else { return Summary(type: decoded.type, balanceSompi: nil, utxoCount: nil) }
        var count = 0
        var balance: UInt64 = 0
        var overflow = false
        for utxo in utxos where utxo.scriptPublicKey == decoded.script {
            count += 1
            let addition = balance.addingReportingOverflow(utxo.amount)
            balance = addition.partialValue
            overflow = overflow || addition.overflow
        }
        return Summary(type: decoded.type, balanceSompi: overflow ? nil : balance, utxoCount: count)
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

                VStack(spacing: 12) {
                    Button {
                        copyCurrentAddress()
                    } label: {
                        Text(currentAddress)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SubtlePressButtonStyle())
                    .accessibilityHint("Copies the full \(addressChain.rawValue.lowercased()) address")
                    .background(Color(.secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    ReceiveAddressDetailsCard(profileID: profile.id, address: currentAddress,
                                              network: activeProfile.network)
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
                Menu {
                    Button("All Addresses") { showingAddressPicker = true }
                    Button {
                        notificationSettings.setTracking(!isCurrentAddressTracked, address: currentAddress,
                            profile: activeProfile,
                            label: "\(addressChain.rawValue) \(selectedAddressIndex + 1)")
                        if let error = notificationSettings.storageError {
                            addressErrorTitle = "Unable to Save Tracking"
                            addressErrorMessage = error
                        }
                    } label: {
                        Label {
                            Text("Track This Address")
                        } icon: {
                            trackingMenuIcon
                        }
                    }
                    .accessibilityValue(isCurrentAddressTracked ? "On" : "Off")
                    .menuActionDismissBehavior(.disabled)
                    .disabled(currentAddress.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .tint(Color(red: 0.20, green: 0.62, blue: 0.57))
                .accessibilityLabel("Address Options")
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

    private var isCurrentAddressTracked: Bool {
        notificationSettings.isTracking(address: currentAddress, network: activeProfile.network)
    }

    private var trackingMenuIcon: Image {
        if isCurrentAddressTracked { return Image(systemName: "checkmark") }
        // Keep the native menu's trailing image column present in both states.
        let placeholder = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { _ in }
        return Image(uiImage: placeholder)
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

private struct ReceiveAddressDetailsCard: View {
    let profileID: UUID
    let address: String
    let network: String
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences

    var body: some View {
        let utxos = syncService.snapshotProfileID == profileID ? syncService.snapshot?.utxos : nil
        let details = AddressDetailsData.summary(address: address, utxos: utxos)
        VStack(spacing: 0) {
            LabeledContent("Address Type", value: details.type ?? "—")
                .padding(.vertical, 8)
            Divider()
            LabeledContent("Address Balance", value: balanceText(details.balanceSompi))
                .padding(.vertical, 8)
            Divider()
            LabeledContent("UTXOs", value: details.utxoCount.map { String($0) } ?? "—")
                .padding(.vertical, 8)
        }
        .font(.subheadline)
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func balanceText(_ sompi: UInt64?) -> String {
        guard let sompi else { return "—" }
        return KasBalanceFormatter.string(from: Double(sompi) / 100_000_000,
            decimalPlaces: preferences.kasBalanceDecimalPlaces)
            + " " + (KaspaNetwork(rawValue: network)?.currencySymbol ?? "KAS")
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
