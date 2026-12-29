import CryptoKit
import SwiftUI
import UIKit

enum KpubQRPayloadError: LocalizedError {
    case invalidHex
    case invalidLength
    case unsupportedTransport
    case invalidKpub
    case invalidMainnetP2PKKey
    case wrongNetwork
    case wrongAddressFormat(WalletAddressFormat)

    var errorDescription: String? {
        switch self {
        case .invalidHex:
            return "The KasSigner QR contained invalid binary data."
        case .invalidLength:
            return "The KasSigner QR contained an unexpected payload length."
        case .unsupportedTransport:
            return "This KasSigner QR format is not supported."
        case .invalidKpub:
            return "This is not a valid account kpub."
        case .invalidMainnetP2PKKey:
            return "Copy the full kpub from your Mainnet P2PK account and paste it again."
        case .wrongNetwork:
            return "This KIP-22 export is for a different network."
        case .wrongAddressFormat(let format):
            return format == .kip22 ? "Choose KIP-22 to import this account." : "Choose P2PK to import this account."
        }
    }
}

enum KpubQRPayload {
    private static let transportVersion: UInt8 = 0x01
    private static let kpubVersion: [UInt8] = [0x03, 0x8f, 0x33, 0x2e]
    private static let accountZero: [UInt8] = [0x80, 0x00, 0x00, 0x00]
    private static let base58Alphabet = Array(
        "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    )

    static func rawKpubHex(from completedPayloadHex: String) throws -> String {
        let hex = completedPayloadHex.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard hex.count == 158 else { throw KpubQRPayloadError.invalidLength }
        guard hex.allSatisfy({ $0.isHexDigit }) else {
            throw KpubQRPayloadError.invalidHex
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(79)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else {
                throw KpubQRPayloadError.invalidHex
            }
            bytes.append(byte)
            index = next
        }

        guard bytes[0] == transportVersion else {
            throw KpubQRPayloadError.unsupportedTransport
        }
        let raw = Array(bytes.dropFirst())
        guard Array(raw[0..<4]) == kpubVersion,
              raw[4] == 3,
              Array(raw[9..<13]) == accountZero,
              raw[45] == 0x02 || raw[45] == 0x03
        else {
            throw KpubQRPayloadError.invalidKpub
        }

        return raw.map { String(format: "%02x", $0) }.joined()
    }

    static func canonicalKpub(from completedPayloadHex: String) throws -> String {
        let rawHex = try rawKpubHex(from: completedPayloadHex)
        var raw: [UInt8] = []
        raw.reserveCapacity(78)
        var index = rawHex.startIndex
        while index < rawHex.endIndex {
            let next = rawHex.index(index, offsetBy: 2)
            guard let byte = UInt8(rawHex[index..<next], radix: 16) else {
                throw KpubQRPayloadError.invalidHex
            }
            raw.append(byte)
            index = next
        }

        let firstHash = SHA256.hash(data: Data(raw))
        let secondHash = SHA256.hash(data: Data(firstHash))
        return base58Encode(raw + Array(secondHash.prefix(4)))
    }

    /// Preserve existing Testnet wallet fingerprints by encoding the same account
    /// as ktub. Version bytes are not part of its derivation path or public key.
    static func canonicalTestnetKpub(_ value: String) throws -> String {
        var raw = try accountPayload(value)
        let testnetVersion: [UInt8] = [0x03, 0x90, 0xa2, 0x41]
        raw.replaceSubrange(0..<4, with: testnetVersion)
        let hash = SHA256.hash(data: Data(SHA256.hash(data: Data(raw))))
        return base58Encode(raw + Array(hash.prefix(4)))
    }

    static func validatedMainnetKpub(_ value: String) throws -> String {
        guard value.hasPrefix("kpub") else { throw KpubQRPayloadError.invalidKpub }
        _ = try accountPayload(value)
        return value
    }

    static func kip22Export(_ value: String) -> (network: KaspaNetwork, key: String)? {
        if value.hasPrefix("kip22m:") { return (.mainnet, String(value.dropFirst(7))) }
        if value.hasPrefix("kip22:") { return (.testnet10, String(value.dropFirst(6))) }
        return nil
    }

    static func importKey(_ value: String, format: WalletAddressFormat, network: KaspaNetwork) throws -> String {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let key: String
        if let export = kip22Export(cleaned) {
            guard export.network == network else { throw KpubQRPayloadError.wrongNetwork }
            guard format == .kip22 else { throw KpubQRPayloadError.wrongAddressFormat(.kip22) }
            key = export.key
        } else {
            key = cleaned
        }
        if network == .testnet10 { return try canonicalTestnetKpub(key) }
        if format == .kip22 { return try validatedMainnetKpub(key) }
        guard key.hasPrefix("kpub") else { throw KpubQRPayloadError.invalidMainnetP2PKKey }
        return key
    }

    /// Parent fingerprint and version are serialization metadata; the account
    /// public key plus chain code define the non-hardened descendants.
    static func sameTestnetAccount(_ lhs: String, _ rhs: String) -> Bool {
        guard let left = try? accountPayload(lhs), let right = try? accountPayload(rhs) else { return false }
        return left[13..<78] == right[13..<78]
    }

    private static func accountPayload(_ value: String) throws -> [UInt8] {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (text.hasPrefix("kpub") || text.hasPrefix("ktub")), text.count <= 128 else {
            throw KpubQRPayloadError.invalidKpub
        }
        var bytes = [Int]() // little-endian base-256
        for character in text {
            guard let digit = base58Alphabet.firstIndex(of: character) else { throw KpubQRPayloadError.invalidKpub }
            var carry = digit
            for index in bytes.indices {
                carry += bytes[index] * 58
                bytes[index] = carry & 255
                carry >>= 8
            }
            while carry > 0 { bytes.append(carry & 255); carry >>= 8 }
        }
        let decoded = Array(repeating: UInt8(0), count: text.prefix(while: { $0 == "1" }).count)
            + bytes.reversed().map { UInt8($0) }
        guard decoded.count == 82 else { throw KpubQRPayloadError.invalidKpub }
        let raw = Array(decoded.prefix(78))
        let checksum = SHA256.hash(data: Data(SHA256.hash(data: Data(raw))))
        let testnetVersion: [UInt8] = [0x03, 0x90, 0xa2, 0x41]
        guard Array(decoded.suffix(4)) == Array(checksum.prefix(4)),
              Array(raw.prefix(4)) == kpubVersion || Array(raw.prefix(4)) == testnetVersion,
              raw[4] == 3, Array(raw[9..<13]) == accountZero,
              raw[45] == 2 || raw[45] == 3 else { throw KpubQRPayloadError.invalidKpub }
        return raw
    }

    private static func base58Encode<C: Collection>(_ bytes: C) -> String
    where C.Element == UInt8 {
        let input = Array(bytes)
        var digits = [0]

        for byte in input {
            var carry = Int(byte)
            for index in digits.indices {
                carry += digits[index] << 8
                digits[index] = carry % 58
                carry /= 58
            }
            while carry > 0 {
                digits.append(carry % 58)
                carry /= 58
            }
        }

        let leadingZeros = input.prefix(while: { $0 == 0 }).count
        let prefix = String(repeating: "1", count: leadingZeros)
        let encoded = digits.reversed().map { base58Alphabet[$0] }
        return prefix + String(encoded)
    }
}

struct AddWalletView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var protectedVaultStore: ProtectedVaultStore
    @EnvironmentObject private var engine: KasSignerEngine
    @EnvironmentObject private var syncService: WalletSyncService
    @EnvironmentObject private var preferences: AppPreferences
    @EnvironmentObject private var discoveryPresentation:
        AccountDiscoveryPresentationModel

    private enum TestnetAccountType: String, CaseIterable {
        case external = "M5Stack Core S3"
        case local = "Hot Wallet"
        case tangem = "Tangem Cards"
    }
    @State private var addressFormat: WalletAddressFormat = .standard
    @State private var testnetAccountType: TestnetAccountType = .external
    @State private var walletName = ""
    @State private var kpub = ""
    @State private var isImporting = false
    @State private var isShowingScanner = false
    @State private var errorMessage: String?
    @State private var duplicateProfile: WalletProfile?
    @State private var scannerFeedback: QRScanFeedback = .idle
    @State private var scannerProgressText: String?
    @State private var lastScannedFrame = ""
    @State private var isProcessingScan = false
    @State private var recoveryWords = ""
    @State private var pendingTestnetWallet: TestnetHotWalletImportResult?
    @State private var showingTestnetWords = false
    @State private var didCopyTestnetWords = false
    @State private var isRestoringTestnetWallet = false
    @StateObject private var testnetImport = TestnetAccountImportCoordinator()

    private let teal = Color(red: 0.20, green: 0.62, blue: 0.57)

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Signing Method", selection: $testnetAccountType) {
                        if preferences.network == .testnet10 {
                            ForEach(TestnetAccountType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        } else {
                            Text(TestnetAccountType.external.rawValue).tag(TestnetAccountType.external)
                            Text(TestnetAccountType.tangem.rawValue).tag(TestnetAccountType.tangem)
                        }
                    }
                    .disabled(isImporting)

                    if !usesTangemImport {
                        Picker("Address Format", selection: $addressFormat) {
                            Text("P2PK").tag(WalletAddressFormat.standard)
                            Text("P2SH (KIP-22)").tag(WalletAddressFormat.kip22)
                        }
                        .disabled(isImporting)
                    }
                }
                if preferences.network == .testnet10 && testnetAccountType == .local {
                    Section("Testnet 10 Account") {
                        TextField("Account name", text: $walletName)
                        Button("Generate 12-word wallet") {
                            Task { await prepareTestnetWallet(restore: false) }
                        }
                        .disabled(walletName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isImporting)
                    }
                    Section("Restore from 12 words") {
                        TextField("Enter 12 recovery words", text: $recoveryWords, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(3...6)
                        Button("Import Account") {
                            Task { await prepareTestnetWallet(restore: true) }
                        }
                        .disabled(walletName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || recoveryWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || isImporting)
                    }
                } else {
                Section("Account") {
                    TextField("Account name", text: $walletName)

                    if usesTangemImport {
                        Button { importTangemAccount() } label: {
                            Label("Scan Tangem Card", systemImage: "wave.3.right")
                        }
                        .disabled(!canImportTangem)
                    } else {
                        TextField("Paste kpub", text: $kpub, axis: .vertical)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .lineLimit(4...8)

                        Button { isShowingScanner = true } label: {
                            Label("Scan kpub", systemImage: "qrcode.viewfinder")
                        }
                        .disabled(isImporting)
                    }
                }

                if preferences.network == .mainnet && !usesTangemImport {
                Text("KasSigner-iOS stores watch-only public wallet data. It never requests or stores the seed phrase or private keys.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled((preferences.network == .testnet10 || usesTangemImport) && isImporting)
                }
                ToolbarItem(placement: .principal) {
                    Text("Add Account")
                        .font(.headline)
                        .foregroundStyle(teal)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if usesPublicImport {
                        Button("Import") { importWallet() }
                            .disabled(!canImport)
                    }
                }
            }
            .task {
                engine.startIfNeeded()
            }
            .fullScreenCover(
                isPresented: $isShowingScanner,
                onDismiss: resetKpubScanner
            ) {
                QRScannerView(
                    feedback: scannerFeedback,
                    progressText: scannerProgressText
                ) { scannedValue in
                    Task { await processKpubScan(scannedValue) }
                }
            }
            .alert(
                "Account Already Added",
                isPresented: Binding(
                    get: { duplicateProfile != nil },
                    set: { isPresented in
                        if !isPresented {
                            duplicateProfile = nil
                        }
                    }
                ),
                presenting: duplicateProfile
            ) { profile in
                Button("View Account") {
                    walletStore.selectedProfileID = profile.id
                    duplicateProfile = nil
                    dismiss()
                }
                Button("Cancel", role: .cancel) {
                    duplicateProfile = nil
                }
            } message: { _ in
                Text("This KasSigner-iOS account is already on this iPhone.")
            }
            .overlay {
                if isImporting && usesPublicImport {
                    AccountDiscoveryLoadingView(
                        progress: discoveryPresentation.progress,
                        detail: discoveryPresentation.detail
                    )
                }
            }
            .sheet(isPresented: $showingTestnetWords, onDismiss: clearTestnetImportDraft) {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("Testnet 10 recovery words")
                                .font(.title2.bold())
                            Text(pendingTestnetWallet?.mnemonic ?? "")
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                            HStack(spacing: 12) {
                                Button {
                                    guard let words = pendingTestnetWallet?.mnemonic else { return }
                                    UIPasteboard.general.string = words
                                    didCopyTestnetWords = UIPasteboard.general.string == words
                                } label: {
                                    Label(didCopyTestnetWords ? "Copied" : "Copy",
                                          systemImage: didCopyTestnetWords ? "checkmark" : "doc.on.doc")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .sensoryFeedback(.success, trigger: didCopyTestnetWords)

                                Button {
                                    Task { await finishTestnetWallet() }
                                } label: {
                                    HStack(spacing: 8) {
                                        if testnetImport.isRunning {
                                            ProgressView()
                                                .tint(.white)
                                        }
                                        Text(testnetImport.errorMessage == nil ? "Add Account" : "Retry")
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .frame(maxWidth: .infinity)
                                .disabled(testnetImport.isRunning)
                            }
                            .frame(maxWidth: .infinity)

                            if testnetImport.isRunning {
                                Text(testnetImport.stage.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let message = testnetImport.errorMessage {
                                Text(message)
                                    .font(.subheadline)
                                    .foregroundStyle(.red)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding()
                    }
                    .navigationTitle("Import Testnet Account")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(testnetImport.hasSavedAccount ? "Close" : "Cancel") {
                                guard testnetImport.close(removeSeed: removeUnsavedTestnetSeed) else { return }
                                showingTestnetWords = false
                            }
                            .disabled(testnetImport.isRunning)
                        }
                    }
                }
                .interactiveDismissDisabled(testnetImport.isRunning || testnetImport.needsSeedCleanup)
            }
        }
        .interactiveDismissDisabled((preferences.network == .testnet10 || usesTangemImport) && (isImporting || testnetImport.isRunning))
        .onChange(of: testnetAccountType) { _, _ in addressFormat = .standard }
        .onChange(of: addressFormat) { _, _ in
            if !usesTangemImport { errorMessage = nil }
        }
        .tint(teal)
    }

    private var usesTangemImport: Bool {
        testnetAccountType == .tangem
    }

    private var canImportTangem: Bool {
        usesTangemImport && !isImporting && !walletName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var usesPublicImport: Bool {
        !usesTangemImport && (preferences.network == .mainnet || testnetAccountType == .external)
    }

    private var canImport: Bool {
        !walletName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !kpub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        engine.isReady &&
        !isImporting
    }

    @MainActor
    private func prepareTestnetWallet(restore: Bool) async {
        guard !isImporting else { return }
        isImporting = true
        errorMessage = nil
        defer { isImporting = false }
        do {
            let result = try await engine.testnetHotWallet(mnemonic: restore ? recoveryWords : nil, addressFormat: addressFormat)
            if let existing = walletStore.profiles.first(where: {
                $0.network == KaspaNetwork.testnet10.rawValue && $0.kpub == result.wallet.kpub
            }) {
                if walletStore.pendingAccountDeletionIDs.contains(existing.id) {
                    errorMessage = "Account cleanup is still pending. Reopen the app before importing this account again."
                    return
                }
                guard existing.addressFormat == result.addressFormat else {
                    errorMessage = "This account key is already saved with a different address format."
                    return
                }
                if !existing.requiresTestnetVaultRecovery {
                    duplicateProfile = existing
                    return
                }
            }
            testnetImport.reset()
            didCopyTestnetWords = false
            pendingTestnetWallet = result
            isRestoringTestnetWallet = restore
            showingTestnetWords = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func finishTestnetWallet() async {
        guard let result = pendingTestnetWallet else { return }
        let completed = await testnetImport.finish(
            result: result, name: walletName, isRestoring: isRestoringTestnetWallet, walletStore: walletStore,
            saveSeed: { try TestnetSeedStore.save($0, for: $1) },
            removeSeed: removeUnsavedTestnetSeed,
            reassociateVaults: { protectedVaultStore.reassociateVaults(to: $0) },
            recoverLegacyVaults: { profile in
                _ = try await protectedVaultStore.recoverLegacyOrphanedVaults(
                    to: profile, knownProfileIDs: Set(walletStore.profiles.map(\.id)), engine: engine
                )
            }
        )
        guard completed else { return }
        showingTestnetWords = false
    }

    private func removeUnsavedTestnetSeed(_ profileID: UUID) throws {
        try TestnetSeedStore.remove(for: profileID)
        try TestnetSeedStore.verifyAbsent(for: profileID)
    }

    private func clearTestnetImportDraft() {
        let savedID = testnetImport.savedProfileID
        let saved = savedID != nil
        pendingTestnetWallet = nil
        recoveryWords = ""
        didCopyTestnetWords = false
        testnetImport.reset()
        isRestoringTestnetWallet = false
        if saved {
            if let profile = walletStore.selectedProfile, profile.id == savedID,
               profile.requiresInitialDiscovery || profile.requiresInitialHistorySync {
                Task { @MainActor in
                    await syncService.refresh(
                        .init(reason: .activation, force: false,
                              addressDiscoveryPolicy: profile.requiresInitialDiscovery ? .comprehensive : .lightweight),
                        profile: profile, walletStore: walletStore, engine: engine, preferences: preferences)
                    guard !Task.isCancelled, walletStore.selectedProfileID == profile.id else { return }
                    syncService.completeTransactionHistoryReconciliation(profileID: profile.id, walletStore: walletStore)
                }
            }
            dismiss()
        }
    }

    @MainActor
    private func processKpubScan(_ scannedValue: String) async {
        let value = scannedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty,
              value != lastScannedFrame,
              !isProcessingScan
        else { return }

        lastScannedFrame = value
        isProcessingScan = true
        defer { isProcessingScan = false }

        guard usesPublicImport else { return }
        let addressFormat = addressFormat
        let network = preferences.network
        do {
            let accountText: String
            if value.hasPrefix("KSBIN:") {
                guard addressFormat == .standard else {
                    throw KpubQRPayloadError.wrongAddressFormat(.standard)
                }
                let frameHex = String(value.dropFirst("KSBIN:".count))
                guard !frameHex.isEmpty,
                      frameHex.count.isMultiple(of: 2),
                      frameHex.allSatisfy({ $0.isHexDigit })
                else { throw KpubQRPayloadError.invalidHex }

                guard let completedHex = try await engine.decodeQRFrame(frameHex) else {
                    let progress = try await engine.decoderProgress()
                    scannerFeedback = .accepted
                    scannerProgressText = "\(progress.count) of \(progress.total) frames received"
                    return
                }
                accountText = try KpubQRPayload.canonicalKpub(from: completedHex)
                try? await engine.resetQRDecoder()
            } else {
                accountText = value
            }

            _ = try await engine.importM5Account(accountText, format: addressFormat, network: network)
            kpub = accountText
            errorMessage = nil
            scannerFeedback = .accepted
            isShowingScanner = false
        } catch {
            scannerFeedback = .rejected
            scannerProgressText = error.localizedDescription
            lastScannedFrame = ""
            try? await engine.resetQRDecoder()
        }
    }

    private func resetKpubScanner() {
        scannerFeedback = .idle
        scannerProgressText = nil
        lastScannedFrame = ""
        isProcessingScan = false
        Task { try? await engine.resetQRDecoder() }
    }

    private func importTangemAccount() {
        guard canImportTangem else { return }
        isImporting = true
        errorMessage = nil
        // Dismiss the keyboard before Tangem presents its native NFC screens.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        let network = preferences.network
        let name = walletName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let profile = try await TangemAccountSetup.importAccount(name: name, network: network)
                guard usesTangemImport, preferences.network == network else {
                    throw TangemProofError.message("The account selection changed. Import again.")
                }
                if let existing = walletStore.profiles.first(where: {
                    $0.network == network.rawValue && KpubQRPayload.sameTestnetAccount($0.kpub, profile.kpub)
                }) {
                    guard !walletStore.pendingAccountDeletionIDs.contains(existing.id) else {
                        throw TangemProofError.message("Account cleanup is still pending.")
                    }
                    duplicateProfile = existing
                    return
                }
                guard walletStore.add(profile) else { throw TangemProofError.message("Unable to save account.") }
                dismiss()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func importWallet() {
        guard canImport, usesPublicImport else { return }
        let format = addressFormat
        isImporting = true
        errorMessage = nil
        discoveryPresentation.start()
        let network = preferences.network
        let cleanedName = walletName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedKpub = kpub.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let imported = try await engine.importM5Account(cleanedKpub, format: format, network: network)
                guard preferences.network == network, usesPublicImport else {
                    throw KasSignerEngine.EngineError.javascript("The network changed. Import the account again.")
                }
                if let existing = walletStore.profiles.first(where: {
                    guard $0.network == network.rawValue else { return false }
                    return $0.kpub == imported.kpub || (network == .testnet10
                        && KpubQRPayload.sameTestnetAccount($0.kpub, imported.kpub))
                }) {
                    guard !walletStore.pendingAccountDeletionIDs.contains(existing.id) else {
                        throw KasSignerEngine.EngineError.javascript("Account cleanup is still pending. Reopen the app before importing this account again.")
                    }
                    guard existing.addressFormat == format else {
                        throw KasSignerEngine.EngineError.javascript("This account key is already saved with a different address format.")
                    }
                    if network == .mainnet || !existing.requiresTestnetVaultRecovery {
                        discoveryPresentation.cancel()
                        duplicateProfile = existing
                        return
                    }
                }
                if network == .testnet10 {
                    let complete = await testnetImport.finishPublic(result: imported, name: cleanedName,
                        walletStore: walletStore, addressFormat: format,
                        reassociateVaults: { protectedVaultStore.reassociateVaults(to: $0) },
                        recoverLegacyVaults: { profile in
                            _ = try await protectedVaultStore.recoverLegacyOrphanedVaults(to: profile,
                                knownProfileIDs: Set(walletStore.profiles.map(\.id)), engine: engine)
                        })
                    discoveryPresentation.cancel()
                    guard complete else { errorMessage = testnetImport.errorMessage; return }
                    clearTestnetImportDraft()
                } else {
                    walletStore.beginPendingImport(try imported.publicProfile(name: cleanedName, network: network, addressFormat: format))
                    dismiss()
                }
            } catch {
                discoveryPresentation.cancel()
                errorMessage = error.localizedDescription
            }
        }
    }
}
