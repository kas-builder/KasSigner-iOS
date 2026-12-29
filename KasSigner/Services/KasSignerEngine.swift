import Foundation
@preconcurrency import WebKit

struct AddressValidationResult: Codable {
    let valid: Bool
    let network: String?
    let normalized: String?
    let reason: String?
}

struct TimeLockedDestinationDescriptor: Decodable {
    let ownerDerivationIndex: UInt32
    let ownerPublicKey: String
    let destinationAddress: String
    let locktimeDAA: UInt64
    let maximumClaimFeeSompi: UInt64
    let nonceHex: String
    let redeemScriptHex: String
    let vaultAddress: String
    var scriptVersion: Int? = nil
    var fundingDescriptorJSON: String? = nil
    var effectiveScriptVersion: Int { scriptVersion ?? 1 }

    enum CodingKeys: String, CodingKey {
        case ownerDerivationIndex = "owner_derivation_index"
        case ownerPublicKey = "owner_public_key"
        case destinationAddress = "destination_address"
        case locktimeDAA = "locktime_daa"
        case maximumClaimFeeSompi = "maximum_claim_fee_sompi"
        case nonceHex = "nonce_hex"
        case redeemScriptHex = "redeem_script_hex"
        case vaultAddress = "vault_address"
        case scriptVersion = "script_version"
    }
}

/// P2PK send sizing, matching the runtime's standard_compute_mass and relay floor.
/// This preview is local; the Rust builder also checks output-dependent storage mass.
enum StandardSendFee {
    static func errorMessage(_ message: String) -> String {
        if let range = message.range(of: #"required amount of [0-9]+"#, options: .regularExpression),
           let amount = message[range].split(separator: " ").last {
            return "Fee too low. Required: \(amount) sompi. Go back to update the transaction."
        }
        return message
    }
    static func estimate(inputCount: Int, outputScriptLengths: [Int], rate: Double, kip22Inputs: Bool = false) -> UInt64? {
        guard (1...8).contains(inputCount), !outputScriptLengths.isEmpty,
              outputScriptLengths.count <= 12,
              outputScriptLengths.allSatisfy({ (1...10_000).contains($0) }),
              rate.isFinite, rate >= 0 else { return nil }
        let compute = 94 + (kip22Inputs ? 1_153 : 1_118) * inputCount
            + outputScriptLengths.reduce(0) { $0 + 18 + $1 + 10 * (2 + $1) }
        let transient = 2 * (94 + (kip22Inputs ? 153 : 118) * inputCount
            + outputScriptLengths.reduce(0) { $0 + 18 + $1 })
        let fee = ceil(Double(max(compute, transient)) * max(100, rate))
        guard fee.isFinite, fee > 0, fee < Double(UInt64.max) else { return nil }
        return UInt64(fee)
    }

    static func requiredFee(summary: PSKTSummary, rate: Double, tangemInputs: Bool = false, kip22Inputs: Bool = false) -> UInt64? {
        guard let inputs = summary.inputs, let outputs = summary.outputs,
              inputs.count == summary.inputCount, outputs.count == summary.outputCount,
              inputs.allSatisfy({ input in
                  if kip22Inputs {
                      guard input.covenantID == nil, let redeem = input.redeemScriptHex, let script = input.scriptHex else { return false }
                      return redeem.count == 68 && redeem.hasPrefix("20") && redeem.hasSuffix("ac") && redeem.allSatisfy(\.isHexDigit)
                          && script.count == 70 && script.hasPrefix("aa20") && script.hasSuffix("87") && script.allSatisfy(\.isHexDigit)
                  }
                  guard input.redeemScriptHex == nil else { return false }
                  if tangemInputs {
                      guard input.covenantID == nil, let script = input.scriptHex else { return false }
                      return script.count == 70 && script.hasPrefix("21") && script.hasSuffix("ab") && script.allSatisfy(\.isHexDigit)
                  }
                  return input.scriptHex?.count == 68
              }),
              outputs.allSatisfy({
                  guard let script = $0.scriptHex else { return false }
                  return !script.isEmpty && script.count.isMultiple(of: 2) && script.allSatisfy(\.isHexDigit)
              }),
              let relayFee = estimate(inputCount: inputs.count,
                  outputScriptLengths: outputs.map { ($0.scriptHex?.count ?? 0) / 2 }, rate: 0, kip22Inputs: kip22Inputs),
              rate.isFinite, rate >= 0,
              inputs.allSatisfy({ $0.covenantID.map { $0.count == 64 && $0.allSatisfy(\.isHexDigit) } ?? true })
        else { return nil }
        let amountsIn = inputs.compactMap(\.amountSompi)
        let amountsOut = outputs.compactMap(\.amountSompi)
        guard amountsIn.count == inputs.count, amountsOut.count == outputs.count,
              amountsIn.allSatisfy({ $0 > 0 }), amountsOut.allSatisfy({ $0 > 0 }) else { return nil }
        // Match pinned Rusty Kaspa's plurality-based storage mass and the
        // builder's truncating fee-rate conversion, including tagged inputs.
        let c: UInt64 = 1_000_000_000_000
        let inputPluralities = inputs.map { $0.covenantID == nil ? UInt64(1) : UInt64(2) }
        let outputPluralities = outputs.map { $0.covenantID == nil ? UInt64(1) : UInt64(2) }
        let inCount = inputPluralities.reduce(0, +)
        let outCount = outputPluralities.reduce(0, +)
        let harmonicOut = zip(amountsOut, outputPluralities).reduce(UInt64(0)) { $0 + c * $1.1 * $1.1 / $1.0 }
        let relaxed = inCount == 1 || outCount == 1 || (inCount == 2 && outCount == 2)
        var inputTerm: UInt64 = 0
        if relaxed {
            inputTerm = zip(amountsIn, inputPluralities).reduce(UInt64(0)) { $0 + c * $1.1 * $1.1 / $1.0 }
        } else {
            var total: UInt64 = 0
            for amount in amountsIn {
                let sum = total.addingReportingOverflow(amount)
                guard !sum.overflow else { return nil }
                total = sum.partialValue
            }
            inputTerm = inCount * (c / max(1, total / inCount))
        }
        let storage = harmonicOut > inputTerm ? harmonicOut - inputTerm : 0
        let compute = 94 + (kip22Inputs ? 1_153 : 1_118) * inputs.count + outputs.reduce(0) {
            let length = ($1.scriptHex?.count ?? 0) / 2
            return $0 + 18 + length + 10 * (2 + length)
        }
        let quotedFee = Double(max(UInt64(compute), storage)) * rate
        guard quotedFee.isFinite, quotedFee >= 0, quotedFee < Double(UInt64.max) else { return nil }
        return max(relayFee, UInt64(quotedFee))
    }
}

struct PreparedVaultTransaction {
    let pskb: String
    let feeSompi: UInt64
    let requiresLowerFeeConfirmation: Bool
}

struct VaultTransactionPolicy: Decodable {
    let recommendedFee: UInt64
    let minimumRelayFee: UInt64
    let actualFee: UInt64

    enum CodingKeys: String, CodingKey {
        case recommendedFee = "recommended_fee"
        case minimumRelayFee = "minimum_relay_fee"
        case actualFee = "actual_fee"
    }
}

struct FeeEstimate: Decodable, Equatable {
    let lowSompiPerGram: Double
    let normalSompiPerGram: Double
    let prioritySompiPerGram: Double
    let suggestedFee: UInt64
    let lowSeconds: Double
    let normalSeconds: Double
    let prioritySeconds: Double

    private enum CodingKeys: String, CodingKey {
        case lowSompiPerGram = "low_sompi_per_gram"
        case normalSompiPerGram = "normal_sompi_per_gram"
        case prioritySompiPerGram = "priority_sompi_per_gram"
        case suggestedFee = "suggested_fee"
        case lowSeconds = "low_seconds"
        case normalSeconds = "normal_seconds"
        case prioritySeconds = "priority_seconds"
    }
}

struct ChangeFeePlan: Decodable, Equatable {
    let feeSompi: UInt64
    let availableChangeSompi: UInt64
    let amountsSompi: [UInt64]

    private enum CodingKeys: String, CodingKey {
        case feeSompi = "fee_sompi"
        case availableChangeSompi = "available_change_sompi"
        case amountsSompi = "amounts_sompi"
    }
}

struct SendDraftInput: Encodable, Hashable {
    let transactionID: String
    let index: UInt32
    let amountSompi: UInt64
    let scriptPublicKey: String
    let covenantID: String?
    let blockDAAScore: UInt64
    let derivationChain: String
    let derivationIndex: UInt32

    init(utxo: WalletUTXO) throws {
        let transactionID = utxo.txID.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let scriptPublicKey = utxo.scriptPublicKey
            .map { String(format: "%02x", $0) }
            .joined()

        guard transactionID.count == 64,
              transactionID.allSatisfy({ $0.isHexDigit })
        else {
            throw SendDraftError.invalidTransactionID
        }

        guard !scriptPublicKey.isEmpty,
              scriptPublicKey.count.isMultiple(of: 2),
              scriptPublicKey.allSatisfy({ $0.isHexDigit })
        else {
            throw SendDraftError.invalidScriptPublicKey
        }

        guard utxo.amount > 0 else {
            throw SendDraftError.zeroValueInput
        }

        guard let derivationChain = utxo.derivationChain,
              derivationChain == "receive" || derivationChain == "change",
              let derivationIndex = utxo.derivationIndex
        else {
            throw SendDraftError.unresolvedInputDerivation(outpoint: utxo.id)
        }

        if let id = utxo.covenantID, id.count != 64 || !id.allSatisfy(\.isHexDigit) {
            throw SendDraftError.invalidCovenantID
        }
        self.covenantID = utxo.covenantID?.lowercased()
        self.transactionID = transactionID.lowercased()
        self.index = utxo.index
        self.amountSompi = utxo.amount
        self.scriptPublicKey = scriptPublicKey.lowercased()
        self.blockDAAScore = utxo.blockDAAScore
        self.derivationChain = derivationChain
        self.derivationIndex = derivationIndex
    }

    private enum CodingKeys: String, CodingKey {
        case transactionID = "tx_id"
        case index
        case amountSompi = "amount"
        case scriptPublicKey = "script_public_key"
        case covenantID = "covenant_id"
        case blockDAAScore = "block_daa_score"
        case derivationChain = "derivation_chain"
        case derivationIndex = "derivation_index"
    }

    var outpointKey: String {
        "\(transactionID):\(index)"
    }
}

struct SendDraft {
    let profile: WalletProfile
    let transactionType: SendTransactionType
    let selectedInputs: [SendDraftInput]
    let recipients: [SendDraftRecipient]
    let destination: String
    let amountSompi: UInt64
    let feeSompi: UInt64
    let feeRateSompiPerGram: Double
    let usesExactFee: Bool
    let sendMax: Bool
    let changeOutputs: [PlannedChangeOutput]
    let selectedTotalSompi: UInt64

    init(
        profile: WalletProfile,
        transactionType: SendTransactionType = .standard,
        selectedUTXOs: [WalletUTXO],
        recipients: [SendDraftRecipient],
        feeSompi: UInt64,
        feeRateSompiPerGram: Double,
        usesExactFee: Bool,
        sendMax: Bool,
        changeOutputs: [PlannedChangeOutput] = []
    ) throws {
        guard !recipients.isEmpty, recipients.count <= 4 else {
            throw SendDraftError.emptyDestination
        }
        guard transactionType != .decoy || recipients.count == 1 else {
            throw SendDraftError.tooManyRecipientsForDecoy
        }
        let normalizedRecipients = recipients.map {
            SendDraftRecipient(
                address: $0.address.trimmingCharacters(in: .whitespacesAndNewlines),
                amountSompi: $0.amountSompi
            )
        }
        guard normalizedRecipients.allSatisfy({ !$0.address.isEmpty }) else {
            throw SendDraftError.emptyDestination
        }
        guard Set(normalizedRecipients.map { $0.address.lowercased() }).count == normalizedRecipients.count else {
            throw SendDraftError.duplicateRecipient
        }
        guard normalizedRecipients.allSatisfy({ $0.amountSompi > 0 }) else {
            throw SendDraftError.zeroAmount
        }

        guard !selectedUTXOs.isEmpty else {
            throw SendDraftError.noSelectedInputs
        }

        guard selectedUTXOs.count <= UTXOCoinControlStore.maximumSelectedUTXOs
        else {
            throw SendDraftError.tooManySelectedInputs
        }

        let selectedInputs = try selectedUTXOs.map { utxo in
            try SendDraftInput(utxo: utxo)
        }

        guard Set(selectedInputs.map { $0.outpointKey }).count == selectedInputs.count
        else {
            throw SendDraftError.duplicateOutpoint
        }

        var selectedTotalSompi: UInt64 = 0

        for input in selectedInputs {
            let addition = selectedTotalSompi.addingReportingOverflow(
                input.amountSompi
            )

            guard !addition.overflow else {
                throw SendDraftError.inputTotalOverflow
            }

            selectedTotalSompi = addition.partialValue
        }

        let recipientTotal = normalizedRecipients.reduce(into: UInt64?.some(0)) { total, recipient in
            guard let current = total else { return }
            let addition = current.addingReportingOverflow(recipient.amountSompi)
            total = addition.overflow ? nil : addition.partialValue
        }
        guard let recipientTotal else { throw SendDraftError.requiredTotalOverflow }
        let required = recipientTotal.addingReportingOverflow(feeSompi)

        guard !required.overflow else {
            throw SendDraftError.requiredTotalOverflow
        }

        guard required.partialValue <= selectedTotalSompi else {
            throw SendDraftError.insufficientSelectedInputs
        }

        self.profile = profile
        self.transactionType = transactionType
        self.selectedInputs = selectedInputs
        self.recipients = normalizedRecipients
        self.destination = normalizedRecipients[0].address
        self.amountSompi = normalizedRecipients[0].amountSompi
        self.feeSompi = feeSompi
        self.feeRateSompiPerGram = feeRateSompiPerGram
        self.usesExactFee = usesExactFee
        self.sendMax = sendMax
        self.changeOutputs = changeOutputs
        self.selectedTotalSompi = selectedTotalSompi
    }
}

enum SendDraftError: LocalizedError {
    case emptyDestination
    case duplicateRecipient
    case tooManyRecipientsForDecoy
    case zeroAmount
    case noSelectedInputs
    case tooManySelectedInputs
    case invalidTransactionID
    case invalidScriptPublicKey
    case invalidCovenantID
    case zeroValueInput
    case duplicateOutpoint
    case inputTotalOverflow
    case requiredTotalOverflow
    case insufficientSelectedInputs
    case unresolvedInputDerivation(outpoint: String)

    var errorDescription: String? {
        switch self {
        case .emptyDestination:
            return "The destination address is empty."
        case .duplicateRecipient:
            return "Each destination address may be used only once."
        case .tooManyRecipientsForDecoy:
            return "Decoy Transaction supports exactly one recipient."
        case .zeroAmount:
            return "The send amount must be greater than zero."
        case .noSelectedInputs:
            return "No UTXOs were selected."
        case .tooManySelectedInputs:
            return "A transaction can use at most 8 selected UTXOs."
        case .invalidTransactionID:
            return "A selected UTXO has an invalid transaction ID."
        case .invalidCovenantID:
            return "A selected input has an invalid covenant ID."
        case .invalidScriptPublicKey:
            return "A selected UTXO has an invalid script public key."
        case .zeroValueInput:
            return "A selected UTXO has a zero amount."
        case .duplicateOutpoint:
            return "The selected UTXOs contain a duplicate outpoint."
        case .inputTotalOverflow:
            return "The selected UTXO total is too large."
        case .requiredTotalOverflow:
            return "The amount and fee total is too large."
        case .insufficientSelectedInputs:
            return "The selected UTXOs cannot cover the amount and fee."
        case let .unresolvedInputDerivation(outpoint):
            return "The selected UTXO \(outpoint) could not be matched to a receive or change address in this wallet."
        }
    }
}

struct SendDraftRecipient: Codable, Equatable {
    let address: String
    let amountSompi: UInt64

    private enum CodingKeys: String, CodingKey {
        case address
        case amountSompi = "amount_sompi"
    }
}



struct PSKTSummary: Decodable, Equatable {
    let transactionVersion: UInt16?
    let lockTime: UInt64?
    let totalInputSompi: UInt64?
    let totalOutputSompi: UInt64?
    let feeSompi: UInt64?
    let inputCount: Int?
    let outputCount: Int?
    let inputs: [PSKTSummaryInput]?
    let outputs: [PSKTSummaryOutput]?
    let finalizeReady: Bool?

    init(
        totalInputSompi: UInt64?, totalOutputSompi: UInt64?, feeSompi: UInt64?,
        inputCount: Int?, outputCount: Int?, inputs: [PSKTSummaryInput]?,
        outputs: [PSKTSummaryOutput]?, finalizeReady: Bool? = nil,
        transactionVersion: UInt16? = nil, lockTime: UInt64? = nil
    ) {
        self.transactionVersion = transactionVersion
        self.lockTime = lockTime
        self.totalInputSompi = totalInputSompi
        self.totalOutputSompi = totalOutputSompi
        self.feeSompi = feeSompi
        self.inputCount = inputCount
        self.outputCount = outputCount
        self.inputs = inputs
        self.outputs = outputs
        self.finalizeReady = finalizeReady
    }

    private enum CodingKeys: String, CodingKey {
        case transactionVersion = "tx_version"
        case lockTime = "lock_time"
        case totalInputSompi = "total_in_sompi"
        case totalOutputSompi = "total_out_sompi"
        case feeSompi = "fee_sompi"
        case inputCount = "input_count"
        case outputCount = "output_count"
        case inputs
        case outputs
        case finalizeReady = "finalize_ready"
    }
}

struct PSKTSummaryInput: Decodable, Equatable {
    let txID: String?
    let index: UInt32?
    let sequence: UInt64?
    let amountSompi: UInt64?
    let covenantID: String?
    let scriptHex: String?
    let redeemScriptHex: String?
    let signaturesPresent: Int?

    init(
        txID: String?, index: UInt32?, amountSompi: UInt64? = nil,
        scriptHex: String? = nil, signaturesPresent: Int? = nil,
        sequence: UInt64? = nil, redeemScriptHex: String? = nil, covenantID: String? = nil
    ) {
        self.txID = txID
        self.index = index
        self.sequence = sequence
        self.amountSompi = amountSompi
        self.covenantID = covenantID
        self.scriptHex = scriptHex
        self.redeemScriptHex = redeemScriptHex
        self.signaturesPresent = signaturesPresent
    }

    private enum CodingKeys: String, CodingKey {
        case txID = "prev_tx_id"
        case index = "prev_index"
        case sequence
        case amountSompi = "amount_sompi"
        case covenantID = "covenant_id"
        case scriptHex = "script_hex"
        case redeemScriptHex = "redeem_script_hex"
        case signaturesPresent = "sigs_present"
    }
}

struct PSKTSummaryOutput: Decodable, Equatable {
    let address: String?
    let amountSompi: UInt64?
    let scriptHex: String?
    let covenantAuthorizingInput: UInt16?
    let covenantID: String?

    init(
        address: String?, amountSompi: UInt64?, scriptHex: String? = nil,
        covenantAuthorizingInput: UInt16? = nil, covenantID: String? = nil
    ) {
        self.address = address
        self.amountSompi = amountSompi
        self.scriptHex = scriptHex
        self.covenantAuthorizingInput = covenantAuthorizingInput
        self.covenantID = covenantID
    }

    private enum CodingKeys: String, CodingKey {
        case address
        case amountSompi = "amount_sompi"
        case scriptHex = "script_hex"
        case covenantAuthorizingInput = "covenant_authorizing_input"
        case covenantID = "covenant_id"
    }
}


struct KasSeeQRFrame: Decodable, Hashable {
    let frameNumber: Int
    let totalFrames: Int
    let svg: String

    private enum CodingKeys: String, CodingKey {
        case frameNumber = "frame_num"
        case totalFrames = "total_frames"
        case svg
    }
}

struct QRDecoderProgress: Decodable, Equatable {
    let count: Int
    let total: Int
    let bits: [Bool]

    private enum CodingKeys: String, CodingKey {
        case count
        case total
        case bits
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        count = try container.decode(Int.self, forKey: .count)
        total = try container.decode(Int.self, forKey: .total)

        if let booleanBits = try? container.decode(
            [Bool].self,
            forKey: .bits
        ) {
            bits = booleanBits
        } else {
            let numericBits = try container.decode(
                [Int].self,
                forKey: .bits
            )
            bits = numericBits.map { $0 != 0 }
        }
    }
}

@MainActor
final class KasSignerEngine: NSObject, ObservableObject {

    @Published private(set) var rpcNotificationVersion = 0

    enum EngineError: LocalizedError {
        case resourceMissing
        case notReady
        case invalidResponse
        case javascript(String)

        var errorDescription: String? {
            switch self {
            case .resourceMissing:
                return "The embedded KasSigner-iOS engine files are missing."
            case .notReady:
                return "KasSigner-iOS is still starting."
            case .invalidResponse:
                return "KasSigner-iOS returned an unreadable response."
            case .javascript(let message):
                return message
            }
        }
    }

    @Published private(set) var isReady = false
    @Published private(set) var statusText = "Starting KasSigner…"

    private let schemeHandler = KasSignerSchemeHandler()
    private let bridgeLoadToken = UUID().uuidString
    private var hasStarted = false
    private var desiredRuntimeActive = true

    private lazy var webView: WKWebView = {
        let configuration = WKWebViewConfiguration()
        // The engine is fully bundled and does not need persistent website
        // storage. Keep transaction and wallet bridge state memory-only.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.userContentController.add(self, name: "kaspi")
        configuration.setURLSchemeHandler(
            schemeHandler,
            forURLScheme: KasSignerSchemeHandler.scheme
        )

        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
#if DEBUG
        if #available(iOS 16.4, *) {
            view.isInspectable = true
        }
#endif
        view.isHidden = true
        return view
    }()

    override init() {
        super.init()
    }

    func startIfNeeded() {
        guard !hasStarted else { return }
        hasStarted = true
        loadEngine()
    }

    func attachedWebView() -> WKWebView {
        startIfNeeded()
        return webView
    }

    func setRuntimeActive(_ active: Bool) async {
        desiredRuntimeActive = active

        guard isReady else { return }

        do {
            _ = try await webView.callAsyncJavaScript(
                "await window.kaspi.setRuntimeActive(active);",
                arguments: ["active": active],
                in: nil,
                contentWorld: .page
            )
        } catch {
            // Activation reconciliation will retry after the engine or
            // WebKit content process becomes ready again.
        }
    }

    func buildUTXOSubscriptionRequest(
        address: String,
        requestID: UInt64,
        tangem: Bool = false,
        kip22: Bool = false
    ) async throws -> Data {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            """
            return Array.from(
                kip22 ? window.kaspi.buildKip22UTXOSubscriptionRequest(address, requestID) : window.kaspi.buildUTXOSubscriptionRequest(address, requestID, tangem)
            );
            """,
            arguments: [
                "address": address,
                "requestID": String(requestID),
                "tangem": tangem, "kip22": kip22
            ],
            in: nil,
            contentWorld: .page
        )

        guard let values = result as? [NSNumber], !values.isEmpty else {
            throw EngineError.invalidResponse
        }

        return Data(values.map { UInt8(truncating: $0) })
    }

    func addressesOwningUTXOs(
        _ utxos: [WalletUTXO],
        profile: WalletProfile
    ) async throws -> [String] {
        guard !utxos.isEmpty else { return [] }
        try await ensureReady()

        let scripts = utxos.map { utxo in
            utxo.scriptPublicKey.map { String(format: "%02x", $0) }.joined()
        }
        let addresses = profile.receiveAddresses + profile.changeAddresses
        let result = try await webView.callAsyncJavaScript(
            """
            const targets = new Set(scripts.map(value => String(value).toLowerCase()));
            return addresses.filter(address => {
                const script = scriptKey(scriptPublicKeyForAddress(address));
                return targets.has(script.toLowerCase());
            });
            """,
            arguments: [
                "scripts": scripts,
                "addresses": addresses
            ],
            in: nil,
            contentWorld: .page
        )

        guard let matched = result as? [String] else {
            throw EngineError.invalidResponse
        }
        return Array(Set(matched)).sorted()
    }

    func tangemSendCall(_ operation: String, arguments: [String: Any]) async throws -> Any {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                let value;
                switch (operation) {
                case "preflight": value = window.kaspi.tangemSendPreflight(args.wire, args.wallet); break;
                case "prepare": value = await window.kaspi.tangemSendPrepare(args.wire, args.wallet, args.node); break;
                case "verify": value = window.kaspi.tangemSendVerify(args.plan, args.signatures); break;
                case "broadcast": value = await window.kaspi.tangemSendBroadcast(args.plan, args.signatures, args.node); break;
                case "status": value = await window.kaspi.tangemSendStatus(args.plan, args.anchor, args.node); break;
                default: throw new Error("Unknown Tangem send operation");
                }
                return {ok: true, value};
            } catch (error) { return {ok: false, error: String(error?.message ?? error)}; }
            """,
            arguments: ["operation": operation, "args": arguments], in: nil, contentWorld: .page)
        guard let envelope = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard envelope["ok"] as? Bool == true else {
            throw EngineError.javascript(envelope["error"] as? String ?? "Tangem send failed.")
        }
        guard let value = envelope["value"] else { throw EngineError.invalidResponse }
        return value
    }

    func prepareTangemSend(_ wire: String, profile: WalletProfile, node: [String: Any]) async throws -> (json: String, plan: TangemNormalSendPlan, anchor: String) {
        guard profile.isTangemWallet, KaspaNetwork(rawValue: profile.network) != nil,
              node["network"] as? String == profile.network else {
            throw EngineError.javascript("Tangem account and node networks do not match.")
        }
        let wallet: [String: Any] = ["kpub": profile.kpub, "receive_addresses": profile.receiveAddresses,
            "change_addresses": profile.changeAddresses, "next_receive_index": profile.nextReceiveIndex,
            "next_change_index": profile.nextChangeIndex]
        guard let raw = try await tangemSendCall("prepare", arguments: ["wire": wire, "wallet": wallet, "node": node]) as? String else {
            throw EngineError.invalidResponse
        }
        guard let envelope = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: String],
              let planJSON = envelope["plan"], let anchor = envelope["anchor"],
              anchor.count == 64, anchor.allSatisfy(\.isHexDigit) else { throw EngineError.invalidResponse }
        let plan = try JSONDecoder().decode(TangemNormalSendPlan.self, from: Data(planJSON.utf8))
        try plan.validate(profile: profile, wire: wire)
        return (planJSON, plan, anchor)
    }

    func importKpub(_ kpub: String, network: KaspaNetwork = .mainnet) async throws -> WalletImportResult {
        try await ensureReady()

        let publicKey = network == .testnet10 ? try KpubQRPayload.canonicalTestnetKpub(kpub)
            : kpub.trimmingCharacters(in: .whitespacesAndNewlines)
        // Reject an invalid public account without emitting an uncaught global
        // JavaScript error that would mark the entire runtime unavailable.
        let result = try await webView.callAsyncJavaScript(
            """
            try { return { ok: true, value: window.kaspi.importKpub(payload) }; }
            catch (error) { return { ok: false, error: String(error?.message ?? error) }; }
            """,
            arguments: ["payload": ["kpub": publicKey, "network": network.rawValue]],
            in: nil, contentWorld: .page)
        guard let envelope = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard envelope["ok"] as? Bool == true else {
            throw EngineError.javascript(envelope["error"] as? String ?? "The public account is invalid.")
        }
        guard let response = envelope["value"] as? String else { throw EngineError.invalidResponse }

        guard
            let data = response.data(using: .utf8),
            let wallet = try? JSONDecoder().decode(
                WalletImportResult.self,
                from: data
            ),
            !wallet.receiveAddresses.isEmpty,
            !wallet.changeAddresses.isEmpty
        else {
            throw EngineError.invalidResponse
        }

        guard wallet.kpub == publicKey,
              (wallet.receiveAddresses + wallet.changeAddresses).allSatisfy({ $0.hasPrefix(network.addressPrefix) }) else {
            throw EngineError.invalidResponse
        }
        return wallet
    }

    func testnetHotWallet(mnemonic: String? = nil, addressFormat: WalletAddressFormat) async throws -> TestnetHotWalletImportResult {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            if (kip22) return window.kaspi.kip22HotWallet(mnemonic);
            const standard = mnemonic == null ? window.kaspi.generateTestnet10Wallet()
                : window.kaspi.restoreTestnet10Wallet(mnemonic);
            return { ...standard, addressFormat: "standard" };
            """,
            arguments: ["mnemonic": mnemonic as Any? ?? NSNull(), "kip22": addressFormat == .kip22],
            in: nil,
            contentWorld: .page
        )
        guard let json = result as? [String: Any] else { throw EngineError.invalidResponse }
        let data = try JSONSerialization.data(withJSONObject: json)
        let imported = try JSONDecoder().decode(TestnetHotWalletImportResult.self, from: data)
        guard imported.addressFormat == addressFormat else {
            throw EngineError.javascript("The wallet engine returned a different address format. The account was not saved.")
        }
        try imported.wallet.validateAddressPools(network: .testnet10, addressFormat: addressFormat)
        return imported
    }


    func validateAddress(
        _ address: String
    ) async throws -> AddressValidationResult {

        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.validateAddress(address);",
            arguments: [
                "address": address
            ],
            in: nil,
            contentWorld: .page
        )

        guard
            let json = result as? [String: Any]
        else {
            throw EngineError.invalidResponse
        }

        let data = try JSONSerialization.data(withJSONObject: json)

        return try JSONDecoder().decode(
            AddressValidationResult.self,
            from: data
        )
    }

    func deriveProtectedVault(
        profile: WalletProfile,
        receiveIndex: Int,
        approvedAddresses: [String],
        recoveryAddress: String,
        emergencyAnytime: Bool,
        delayDAA: UInt64,
        scriptVersion: Int = 2
    ) async throws -> ProtectedVaultDescriptor {
        guard !profile.isKip22Wallet else { throw EngineError.javascript("Programmable UTXOs are not available for KIP-22 accounts yet.") }
        guard !profile.isTangemWallet else { throw EngineError.javascript("Programmable UTXOs are not available for Tangem accounts yet.") }
        guard [KaspaNetwork.mainnet.rawValue, KaspaNetwork.testnet10.rawValue].contains(profile.network) else {
            throw EngineError.javascript(
                "Unsupported vault network."
            )
        }
        guard [2, 3, 4].contains(scriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.deriveProtectedVault(kpub, receiveIndex, approvedAddresses, recoveryAddress, delayDAA, emergencyAnytime, network, scriptVersion);",
            arguments: [
                "kpub": profile.kpub,
                "receiveIndex": receiveIndex,
                "approvedAddresses": approvedAddresses,
                "recoveryAddress": recoveryAddress,
                "emergencyAnytime": emergencyAnytime,
                "delayDAA": String(delayDAA),
                "network": profile.network,
                "scriptVersion": scriptVersion
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? [String: Any] else {
            throw EngineError.invalidResponse
        }
        let data = try JSONSerialization.data(withJSONObject: json)
        var descriptor = try JSONDecoder().decode(ProtectedVaultDescriptor.self, from: data)
        descriptor.fundingDescriptorJSON = String(data: data, encoding: .utf8)
        return descriptor
    }

    func inspectExternalPending(root: String, parent: String, spend: String, transactionID: String,
        nodeConfiguration: [String: Any]) async throws -> ExternalPendingWithdrawalCandidate? {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: window.kaspi.inspectExternalPending(root, parent, spend, transactionID, nodeConfig)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "parent": parent, "spend": spend, "transactionID": transactionID,
                              "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        if response["error"] != nil { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard let json = response["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(ExternalPendingWithdrawalCandidate?.self, from: Data(json.utf8))
    }

    func verifyExternalPending(root: String, parent: String, spend: String, transactionID: String,
                               nodeConfiguration: [String: Any]) async throws -> VerifiedExternalPendingWithdrawal? {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: await window.kaspi.verifyExternalPending(root, parent, spend, transactionID, nodeConfig)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "parent": parent, "spend": spend, "transactionID": transactionID,
                              "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        if response["error"] != nil { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard let json = response["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(VerifiedExternalPendingWithdrawal?.self, from: Data(json.utf8))
    }

    func verifyExternalPendingCompletion(root: String, pending: ProtectedVault.PendingWithdrawal,
        parent: String, spend: String, transactionID: String, blockHash: String,
        nodeConfiguration: [String: Any]) async throws -> VerifiedExternalPendingCompletion? {
        try await ensureReady()
        guard let source = pending.pendingOutpoint else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: await window.kaspi.verifyExternalPendingCompletion(root, destination, address, parent, spend, transactionID, source, blockHash, nodeConfig)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "destination": pending.destinationAddress, "address": pending.pendingAddress,
                              "parent": parent, "spend": spend, "transactionID": transactionID, "source": source,
                              "blockHash": blockHash, "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        if response["error"] != nil { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard let json = response["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(VerifiedExternalPendingCompletion?.self, from: Data(json.utf8))
    }

    func vaultLiveOutputScript(redeem: String, address: String, network: KaspaNetwork) async throws -> [UInt8] {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.vaultLiveOutputScript(root, address, network);",
            arguments: ["root": redeem, "address": address, "network": network.rawValue], in: nil, contentWorld: .page)
        guard let hex = result as? String, hex.count == 70 else { throw EngineError.invalidResponse }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<end], radix: 16) else { throw EngineError.invalidResponse }
            bytes.append(byte); index = end
        }
        return bytes
    }

    func finalizedVaultHistoryBody(_ wire: String) async throws -> VaultHistoryBody {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.finalizedVaultHistoryBody(wire);",
            arguments: ["wire": wire], in: nil, contentWorld: .page)
        guard let json = result as? String,
              let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let id = object["transactionID"] as? String, let body = object["body"] as? [String: Any] else { throw EngineError.invalidResponse }
        return .init(transactionID: id, body: try ExternalVaultDiscoveryClient.encodeBody(body))
    }

    func verifyVaultHistoryBody(_ body: String, transactionID: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.verifyVaultHistoryBody(body, id);",
            arguments: ["body": body, "id": transactionID], in: nil, contentWorld: .page)
        guard let body = result as? String else { throw EngineError.invalidResponse }
        return body
    }

    func fetchVaultHistoryBody(id: String, blocks: [String], nodeConfiguration: [String: Any]) async throws -> String {
        try await ensureReady()
        guard ExternalVaultDiscoveryClient.validID(id), !blocks.isEmpty, blocks.count <= 100,
              blocks.allSatisfy(ExternalVaultDiscoveryClient.validID) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        for block in blocks {
            let result = try await webView.callAsyncJavaScript("""
                try { return {value: await window.kaspi.fetchVaultHistoryBody(id, block, nodeConfig)}; }
                catch (_) { return {error: true}; }
                """, arguments: ["id": id, "block": block, "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
            if let response = result as? [String: Any], let body = response["value"] as? String { return body }
        }
        throw ExternalVaultDiscoveryError.incompleteHistory
    }

    func externalTransactionIsAccepted(id: String, blocks: [String], nodeConfiguration: [String:Any]) async throws -> Bool {
        try await ensureReady()
        guard !blocks.isEmpty, blocks.count <= 100, blocks.allSatisfy(ExternalVaultDiscoveryClient.validID) else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        for block in blocks {
            let result = try await webView.callAsyncJavaScript(
                "return await window.kaspi.externalTransactionIsAccepted(id, block, nodeConfig);",
                arguments: ["id": id, "block": block, "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
            guard let accepted = result as? Bool else { throw EngineError.invalidResponse }
            if accepted { return true }
        }
        return false
    }

    func inspectExternalRootCompletion(root: String, parent: String, spend: String,
        transactionID: String, source: String) async throws -> VerifiedExternalRootCompletion {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: window.kaspi.inspectExternalRootCompletion(root, parent, spend, transactionID, source)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "parent": parent, "spend": spend, "transactionID": transactionID, "source": source],
            in: nil, contentWorld: .page)
        guard let response = result as? [String:Any], let json = response["value"] as? String else {
            throw ExternalVaultDiscoveryError.incompleteHistory
        }
        return try JSONDecoder().decode(VerifiedExternalRootCompletion.self, from: Data(json.utf8))
    }

    func verifyExternalRootCompletion(root: String, address: String, parent: String, spend: String,
        transactionID: String, source: String, blockHash: String,
        nodeConfiguration: [String: Any]) async throws -> VerifiedExternalRootCompletion? {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: await window.kaspi.verifyExternalRootCompletion(root, address, parent, spend, transactionID, source, blockHash, nodeConfig)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "address": address, "parent": parent, "spend": spend,
                              "transactionID": transactionID, "source": source, "blockHash": blockHash,
                              "nodeConfig": nodeConfiguration], in: nil, contentWorld: .page)
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        if response["error"] != nil { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard let json = response["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(VerifiedExternalRootCompletion?.self, from: Data(json.utf8))
    }

    func verifyExternalTimeLockedClaim(draft: TimeLockedVaultSetupDraft, parent: String, spend: String,
        transactionID: String, blockHash: String, nodeConfiguration: [String:Any]) async throws -> VerifiedExternalTimeLockedClaim? {
        try await ensureReady()
        guard let root = draft.redeemScriptHex, let address = draft.vaultAddress,
              let funding = draft.fundingTransactionID, let amount = draft.amountSompi,
              let covenant = draft.covenantID else { throw ExternalVaultDiscoveryError.incompleteHistory }
        let result = try await webView.callAsyncJavaScript("""
            try { return {value: await window.kaspi.verifyExternalTimeLockedClaim(root, address, parent, spend, transactionID, funding, index, amount, covenant, blockHash, nodeConfig)}; }
            catch (error) { return {error: String(error)}; }
            """, arguments: ["root": root, "address": address, "parent": parent, "spend": spend,
                              "transactionID": transactionID, "funding": funding, "index": draft.fundingOutputIndex.map(String.init) ?? "",
                              "amount": String(amount), "covenant": covenant, "blockHash": blockHash, "nodeConfig": nodeConfiguration],
            in: nil, contentWorld: .page)
        guard let response = result as? [String:Any] else { throw EngineError.invalidResponse }
        if response["error"] != nil { throw ExternalVaultDiscoveryError.incompleteHistory }
        guard let json = response["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(VerifiedExternalTimeLockedClaim?.self, from: Data(json.utf8))
    }

    func getTestnet10DAAScore(nodeConfiguration: [String: Any]) async throws -> UInt64 {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            "return await window.kaspi.getVirtualDAAScore(nodeConfig);",
            arguments: ["nodeConfig": nodeConfiguration],
            in: nil,
            contentWorld: .page
        )
        guard let score = result as? String, let value = UInt64(score) else {
            throw EngineError.invalidResponse
        }
        return value
    }

    func deriveTimeLockedDestination(
        profile: WalletProfile,
        receiveIndex: Int,
        destination: String,
        locktimeDAA: UInt64,
        nonceHex: String? = nil,
        scriptVersion: Int = 1
    ) async throws -> TimeLockedDestinationDescriptor {
        guard !profile.isKip22Wallet else { throw EngineError.javascript("Programmable UTXOs are not available for KIP-22 accounts yet.") }
        guard [KaspaNetwork.mainnet.rawValue, KaspaNetwork.testnet10.rawValue].contains(profile.network) else {
            throw EngineError.javascript("Unsupported vault network.")
        }
        guard [1, 2, 3].contains(scriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.deriveTimeLockedDestination(kpub, index, destination, locktime, network, nonceHex, scriptVersion);",
            arguments: [
                "kpub": profile.kpub,
                "index": receiveIndex,
                "destination": destination,
                "locktime": String(locktimeDAA),
                "network": profile.network,
                "nonceHex": nonceHex ?? "",
                "scriptVersion": scriptVersion
            ],
            in: nil,
            contentWorld: .page
        )
        guard let json = result as? [String: Any] else { throw EngineError.invalidResponse }
        let data = try JSONSerialization.data(withJSONObject: json)
        var descriptor = try JSONDecoder().decode(TimeLockedDestinationDescriptor.self, from: data)
        descriptor.fundingDescriptorJSON = String(data: data, encoding: .utf8)
        return descriptor
    }


    func getFeeEstimate(
        nodeConfiguration: [String: Any]
    ) async throws -> FeeEstimate {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return await window.kaspi.getFeeEstimate(nodeConfig);",
            arguments: [
                "nodeConfig": nodeConfiguration
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(FeeEstimate.self, from: data)
        } catch {
            throw EngineError.javascript(
                "Kaspa fee estimate could not be decoded: \(error.localizedDescription)"
            )
        }
    }


    func buildUnsignedPSKB(from draft: SendDraft) async throws -> String {
        if draft.profile.isTangemWallet {
            guard KaspaNetwork(rawValue: draft.profile.network) != nil,
                  draft.profile.tangem?.accountPath == TangemProofAccount.accountPath,
                  draft.profile.tangem?.cardID.isEmpty == false else {
                throw EngineError.javascript("Unsupported Tangem signing account.")
            }
        }
        try await ensureReady()

        var wallet: [String: Any] = [
            "kpub": draft.profile.kpub,
            "receive_addresses": draft.profile.receiveAddresses,
            "change_addresses": draft.profile.changeAddresses,
            "next_receive_index": draft.profile.nextReceiveIndex,
            "next_change_index": draft.profile.nextChangeIndex
        ]

        let utxosData: Data

        do {
            utxosData = try JSONEncoder().encode(draft.selectedInputs)
        } catch {
            throw EngineError.javascript(
                "Selected UTXOs could not be encoded: \(error.localizedDescription)"
            )
        }

        guard let utxosJSON = String(data: utxosData, encoding: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        let changeOutputsData = try JSONEncoder().encode(draft.changeOutputs)
        let recipientsData = try JSONEncoder().encode(draft.recipients)
        guard let changeOutputsJSON = String(data: changeOutputsData, encoding: .utf8),
              let recipientsJSON = String(data: recipientsData, encoding: .utf8) else {
            throw EngineError.invalidResponse
        }

        if draft.profile.isKip22Wallet {
            guard draft.profile.isMainnetKip22M5Wallet
                || (draft.profile.network == KaspaNetwork.testnet10.rawValue && !draft.profile.isTangemWallet) else {
                throw EngineError.javascript("Unsupported KIP-22 signing account.")
            }
            wallet["address_format"] = "kip22"
            wallet["network"] = draft.profile.network
        }
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.buildUnsignedPSKB(
                    wallet,
                    transactionMode,
                    recipientsJSON,
                    feeSompi,
                    feeRateSompiPerGram,
                    usesExactFee,
                    sendMax,
                    changeOutputsJSON,
                    utxosJSON
                );
                return { ok: true, value };
            } catch (error) {
                return {
                    ok: false,
                    error: String(error?.message ?? error)
                };
            }
            """,
            arguments: [
                "wallet": wallet,
                "transactionMode": draft.transactionType.rawValue,
                "recipientsJSON": recipientsJSON,
                "feeSompi": String(draft.feeSompi),
                "feeRateSompiPerGram": draft.feeRateSompiPerGram,
                "usesExactFee": draft.usesExactFee,
                "sendMax": draft.sendMax,
                "changeOutputsJSON": changeOutputsJSON,
                "utxosJSON": utxosJSON
            ],
            in: nil,
            contentWorld: .page
        )

        guard let response = result as? [String: Any],
              let succeeded = response["ok"] as? Bool
        else {
            throw EngineError.invalidResponse
        }

        guard succeeded else {
            let message = response["error"] as? String
                ?? "The transaction runtime rejected the selected inputs."
            throw EngineError.javascript(message)
        }

        guard let pskb = response["value"] as? String else {
            throw EngineError.invalidResponse
        }

        let normalized = pskb.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !normalized.isEmpty,
              normalized.count.isMultiple(of: 2),
              normalized.allSatisfy({ $0.isHexDigit })
        else {
            throw EngineError.javascript(
                "The unsigned PSKB response was not valid hexadecimal."
            )
        }

        if draft.profile.isTangemWallet {
            _ = try await tangemSendCall("preflight", arguments: ["wire": normalized.lowercased(), "wallet": wallet])
        }
        return normalized.lowercased()
    }

    func planChangeOutputs(from draft: SendDraft) async throws -> ChangeFeePlan {
        try await ensureReady()

        let wallet: [String: Any] = [
            "kpub": draft.profile.kpub,
            "receive_addresses": draft.profile.receiveAddresses,
            "change_addresses": draft.profile.changeAddresses,
            "next_receive_index": draft.profile.nextReceiveIndex,
            "next_change_index": draft.profile.nextChangeIndex
        ]
        let utxosData = try JSONEncoder().encode(draft.selectedInputs)
        let changeOutputsData = try JSONEncoder().encode(draft.changeOutputs)
        let recipientsData = try JSONEncoder().encode(draft.recipients)
        guard let utxosJSON = String(data: utxosData, encoding: .utf8),
              let changeOutputsJSON = String(data: changeOutputsData, encoding: .utf8),
              let recipientsJSON = String(data: recipientsData, encoding: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = window.kaspi.planChangeOutputs(
                    wallet,
                    transactionMode,
                    recipientsJSON,
                    feeSompi,
                    feeRateSompiPerGram,
                    usesExactFee,
                    changeOutputsJSON,
                    utxosJSON
                );
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: [
                "wallet": wallet,
                "transactionMode": draft.transactionType.rawValue,
                "recipientsJSON": recipientsJSON,
                "feeSompi": String(draft.feeSompi),
                "feeRateSompiPerGram": draft.feeRateSompiPerGram,
                "usesExactFee": draft.usesExactFee,
                "changeOutputsJSON": changeOutputsJSON,
                "utxosJSON": utxosJSON
            ],
            in: nil,
            contentWorld: .page
        )
        guard let response = result as? [String: Any],
              let succeeded = response["ok"] as? Bool
        else {
            throw EngineError.invalidResponse
        }
        guard succeeded else {
            throw EngineError.javascript(
                response["error"] as? String ?? "The fee calculation failed."
            )
        }
        guard let json = response["value"] as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.invalidResponse
        }
        return try JSONDecoder().decode(ChangeFeePlan.self, from: data)
    }



    func vaultTransactionPolicy(_ wire: String, rate: Double = 100,
                                requireRelayFee: Bool = true) async throws -> VaultTransactionPolicy {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                return { ok: true, value: window.kaspi.vaultTransactionPolicy(wire, rate, requireRelayFee) };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: ["wire": wire, "rate": rate, "requireRelayFee": requireRelayFee],
            in: nil, contentWorld: .page)
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(response["error"] as? String ?? "Vault transaction policy check failed.")
        }
        guard let json = response["value"] as? String, let data = json.data(using: .utf8) else {
            throw EngineError.invalidResponse
        }
        return try JSONDecoder().decode(VaultTransactionPolicy.self, from: data)
    }

    func prepareVaultTransaction(
        rate: Double, maximumFee: UInt64 = 10_000_000, relayMinimumOnly: Bool = false,
        build: (UInt64) async throws -> String
    ) async throws -> (pskb: String, feeSompi: UInt64) {
        var fee: UInt64 = 1
        // Output-dependent storage mass changes when fees change. Rebuild and
        // recheck the actual output, retaining the smallest sufficient iterate.
        for _ in 0..<32 {
            guard fee <= maximumFee else {
                throw EngineError.javascript("The required fee exceeds this vault's maximum fee. Try again later.")
            }
            let wire = try await build(fee)
            let policy = try await vaultTransactionPolicy(wire, rate: rate, requireRelayFee: false)
            let required = relayMinimumOnly ? policy.minimumRelayFee : policy.recommendedFee
            if required <= fee {
                _ = try await vaultTransactionPolicy(wire)
                return (wire, fee)
            }
            fee = required
        }
        throw EngineError.javascript("A safe vault fee could not be calculated for this balance.")
    }

    /// Funding has no covenant spend-fee cap. Price its actual tagged outputs,
    /// retaining an already reviewed sufficient fee when the live quote falls.
    func prepareVaultFundingTransaction(
        initialFee: UInt64, rate: Double?,
        build: (UInt64) async throws -> String
    ) async throws -> (pskb: String, feeSompi: UInt64) {
        guard initialFee > 0, rate.map({ $0.isFinite && $0 > 0 }) ?? true else {
            throw EngineError.javascript("Invalid funding fee or network fee rate.")
        }
        var fee = initialFee
        for _ in 0..<32 {
            let wire = try await build(fee)
            let policy = try await vaultTransactionPolicy(wire, rate: rate ?? 100, requireRelayFee: false)
            let required = rate == nil ? policy.minimumRelayFee : policy.recommendedFee
            if fee >= required {
                _ = try await vaultTransactionPolicy(wire)
                return (wire, fee)
            }
            guard rate != nil else {
                throw EngineError.javascript("Fee too low. Required: \(required) sompi. Update the custom fee.")
            }
            fee = required
        }
        throw EngineError.javascript("A safe funding fee could not be calculated for this balance.")
    }

    func prepareVaultTransactionWithFeeOption(
        rate: Double?, maximumFee: UInt64 = 10_000_000,
        build: (UInt64) async throws -> String
    ) async throws -> PreparedVaultTransaction {
        var normalError: Error?
        if let rate {
            guard rate.isFinite, rate >= 0 else {
                throw EngineError.javascript("The node returned an invalid fee rate.")
            }
            do {
                let normal = try await prepareVaultTransaction(rate: rate, maximumFee: maximumFee, build: build)
                return PreparedVaultTransaction(pskb: normal.pskb, feeSompi: normal.feeSompi,
                                                requiresLowerFeeConfirmation: false)
            } catch {
                normalError = error
            }
        }
        do {
            let relay = try await prepareVaultTransaction(rate: 100, maximumFee: maximumFee,
                relayMinimumOnly: true, build: build)
            return PreparedVaultTransaction(pskb: relay.pskb, feeSompi: relay.feeSompi,
                                            requiresLowerFeeConfirmation: true)
        } catch {
            throw normalError ?? error
        }
    }

    func validateProtectedVaultPendingExits(
        _ wire: String, vault: ProtectedVault, destination: String, network: KaspaNetwork
    ) async throws {
        guard let address = vault.vaultAddress,
              CovenantNetworkPolicy.hasExpectedAddressPrefix(address, network: network),
              CovenantNetworkPolicy.hasExpectedAddressPrefix(destination, network: network) else {
            throw EngineError.javascript("The pending withdrawal does not match the selected network.")
        }
        let summary = try await summarizePSKB(wire, network: network)
        guard let output = summary.outputs?.first, let amount = output.amountSompi,
              let script = output.scriptHex, script.count.isMultiple(of: 2),
              script.allSatisfy(\.isHexDigit), let covenantID = output.covenantID else {
            throw EngineError.javascript("The pending withdrawal output could not be verified.")
        }
        let bytes = stride(from: 0, to: script.count, by: 2).compactMap {
            UInt8(script.dropFirst($0).prefix(2), radix: 16)
        }
        // Prospective output for sizing only. Never signed or broadcast.
        let pending = WalletUTXO(txID: String(repeating: "0", count: 64), index: 0,
            amount: amount, scriptPublicKey: bytes, blockDAAScore: 0, covenantID: covenantID)
        for path in ["mature", "cancel"] {
            _ = try await prepareVaultTransaction(rate: 100, maximumFee: vault.maximumFeeSompi, relayMinimumOnly: true) { fee in
                try await self.buildProtectedVaultV2PendingSpendPSKB(
                    utxo: pending, vault: vault, committedDestination: destination,
                    path: path, feeSompi: fee)
            }
        }
    }

    func buildProtectedVaultFundingPSKB(
        profile: WalletProfile,
        selectedInputs: [WalletUTXO],
        vault: ProtectedVault,
        amountSompi: UInt64,
        feeSompi: UInt64,
        changeIndex: Int? = nil,
        requireRelayFee: Bool = true
    ) async throws -> String {
        guard let index = vault.ownerDerivationIndex,
              let recovery = vault.recoveryAddress,
              let recoveryPath = vault.recoveryPath else {
            throw EngineError.javascript("Vault rules are incomplete.")
        }
        // Preserve the existing creation minimum while fee-policy work remains.
        guard amountSompi >= 10_000_000 else {
            throw EngineError.javascript("Vault deposit must be at least 0.1 \(KaspaNetwork(rawValue: profile.network)?.currencySymbol ?? "KAS").")
        }
        let descriptor = try await deriveProtectedVault(
            profile: profile, receiveIndex: index,
            approvedAddresses: vault.approvedAddresses, recoveryAddress: recovery,
            emergencyAnytime: recoveryPath == .emergencyAnytime,
            delayDAA: try protectedVaultDelayDAA(vault),
            scriptVersion: vault.effectiveScriptVersion
        )
        guard descriptor.ownerPublicKey.caseInsensitiveCompare(vault.ownerPublicKey ?? "") == .orderedSame,
              descriptor.redeemScriptHex.caseInsensitiveCompare(vault.redeemScriptHex ?? "") == .orderedSame,
              descriptor.vaultAddress.caseInsensitiveCompare(vault.vaultAddress ?? "") == .orderedSame,
              let fundingJSON = descriptor.fundingDescriptorJSON else {
            throw EngineError.javascript("Saved vault rules do not match the funding address.")
        }
        return try await buildProtectedVaultFundingPSKB(
            profile: profile, selectedInputs: selectedInputs,
            vaultAddress: descriptor.vaultAddress, amountSompi: amountSompi,
            feeSompi: feeSompi, changeIndex: changeIndex, descriptorJSON: fundingJSON, requireRelayFee: requireRelayFee
        )
    }

    func buildProtectedVaultFundingPSKB(
        profile: WalletProfile,
        selectedInputs: [WalletUTXO],
        vaultAddress: String,
        amountSompi: UInt64,
        feeSompi: UInt64,
        changeIndex: Int? = nil,
        descriptorJSON: String? = nil,
        requireRelayFee: Bool = true
    ) async throws -> String {
        guard [KaspaNetwork.mainnet.rawValue, KaspaNetwork.testnet10.rawValue].contains(profile.network) else {
            throw EngineError.javascript(
                "Unsupported vault network."
            )
        }
        try await ensureReady()
        let fundingChangeIndex = changeIndex ?? profile.nextChangeIndex
        guard profile.changeAddresses.indices.contains(fundingChangeIndex) else {
            throw EngineError.javascript("The selected change address is unavailable.")
        }
        let wallet: [String: Any] = [
            "kpub": profile.kpub,
            "receive_addresses": profile.receiveAddresses,
            "change_addresses": profile.changeAddresses,
            "next_receive_index": profile.nextReceiveIndex,
            "next_change_index": fundingChangeIndex
        ]
        let utxosData = try JSONEncoder().encode(selectedInputs)
        guard let utxosJSON = String(data: utxosData, encoding: .utf8) else {
            throw EngineError.invalidResponse
        }
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.buildProtectedVaultFundingPSKB(
                    wallet, vaultAddress, amountSompi, feeSompi, utxosJSON, descriptorJSON
                );
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: [
                "wallet": wallet,
                "vaultAddress": vaultAddress,
                "amountSompi": String(amountSompi),
                "feeSompi": String(feeSompi),
                "utxosJSON": utxosJSON,
                "descriptorJSON": descriptorJSON ?? ""
            ],
            in: nil,
            contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(response["error"] as? String ?? "Tagged vault funding failed.")
        }
        guard let value = response["value"] as? String else { throw EngineError.invalidResponse }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, normalized.count.isMultiple(of: 2),
              normalized.allSatisfy(\.isHexDigit) else {
            throw EngineError.javascript("The tagged funding PSKB was not valid hexadecimal.")
        }
        _ = try await vaultTransactionPolicy(normalized, requireRelayFee: requireRelayFee)
        return normalized
    }

    func buildTimeLockedClaimPSKB(
        utxo: WalletUTXO, descriptor: TimeLockedDestinationDescriptor,
        feeSompi: UInt64
    ) async throws -> String {
        guard [1, 2, 3].contains(descriptor.effectiveScriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()
        let data = try JSONEncoder().encode(utxo)
        guard let utxoJSON = String(data: data, encoding: .utf8) else {
            throw EngineError.invalidResponse
        }
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = window.kaspi.buildTimeLockedClaimPSKB(
                    utxoJSON, ownerPublicKey, destination, locktimeDAA, nonceHex, feeSompi, scriptVersion
                );
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: [
                "utxoJSON": utxoJSON,
                "ownerPublicKey": descriptor.ownerPublicKey,
                "destination": descriptor.destinationAddress,
                "locktimeDAA": String(descriptor.locktimeDAA),
                "nonceHex": descriptor.nonceHex,
                "scriptVersion": descriptor.effectiveScriptVersion,
                "feeSompi": String(feeSompi)
            ], in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(response["error"] as? String ?? "Claim construction failed.")
        }
        guard let value = response["value"] as? String else { throw EngineError.invalidResponse }
        return value
    }

    func signTestnet10TimeLockedClaimPSKB(
        _ wireHex: String, mnemonic: String, receiveIndex: UInt32
    ) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = window.kaspi.signTestnet10TimeLockedClaimPSKB(
                    wireHex, mnemonic, receiveIndex
                );
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: [
                "wireHex": wireHex, "mnemonic": mnemonic,
                "receiveIndex": Int(receiveIndex)
            ], in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(response["error"] as? String ?? "Claim signing failed.")
        }
        guard let value = response["value"] as? String else { throw EngineError.invalidResponse }
        return value
    }

    func buildProtectedVaultApprovedSpendPSKB(
        utxo: WalletUTXO,
        redeemScriptHex: String,
        approvedAddress: String,
        feeSompi: UInt64
    ) async throws -> String {
        try await ensureReady()
        let utxoData = try JSONEncoder().encode(utxo)
        guard let utxoJSON = String(data: utxoData, encoding: .utf8) else {
            throw EngineError.invalidResponse
        }
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = window.kaspi.buildProtectedVaultApprovedSpendPSKB(
                    utxoJSON, redeemScriptHex, approvedAddress, feeSompi
                );
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: [
                "utxoJSON": utxoJSON,
                "redeemScriptHex": redeemScriptHex,
                "approvedAddress": approvedAddress,
                "feeSompi": String(feeSompi)
            ],
            in: nil,
            contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(
                response["error"] as? String ?? "The vault spend runtime rejected the transaction."
            )
        }
        guard let value = response["value"] as? String else { throw EngineError.invalidResponse }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, normalized.count.isMultiple(of: 2),
              normalized.allSatisfy(\.isHexDigit) else { throw EngineError.invalidResponse }
        return normalized
    }

    func buildProtectedVaultV2SpendPSKB(
        utxo: WalletUTXO,
        vault: ProtectedVault,
        destination: String,
        path: String,
        feeSompi: UInt64
    ) async throws -> String {
        guard [2, 3, 4].contains(vault.effectiveScriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()
        guard let owner = vault.ownerPublicKey,
              let recovery = vault.recoveryAddress,
              let recoveryPath = vault.recoveryPath else {
            throw EngineError.javascript("Vault recovery rules are missing.")
        }
        let utxoJSON = String(decoding: try JSONEncoder().encode(utxo), as: UTF8.self)
        let delayDAA = try protectedVaultDelayDAA(vault)
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.buildProtectedVaultV2SpendPSKB(utxoJSON, owner, approved, recovery, destination, delayDAA, emergency, path, fee, scriptVersion);",
            arguments: [
                "utxoJSON": utxoJSON, "owner": owner,
                "approved": vault.approvedAddresses, "recovery": recovery,
                "destination": destination, "delayDAA": String(delayDAA),
                "emergency": recoveryPath == .emergencyAnytime,
                "scriptVersion": vault.effectiveScriptVersion,
                "path": path, "fee": String(feeSompi)
            ], in: nil, contentWorld: .page
        )
        guard let signed = result as? String, !signed.isEmpty else { throw EngineError.invalidResponse }
        return signed
    }

    func buildProtectedVaultV2PendingSpendPSKB(
        utxo: WalletUTXO,
        vault: ProtectedVault,
        committedDestination: String,
        path: String,
        feeSompi: UInt64
    ) async throws -> String {
        guard [2, 3, 4].contains(vault.effectiveScriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()
        guard let owner = vault.ownerPublicKey, let recovery = vault.recoveryAddress else {
            throw EngineError.javascript("Vault recovery rules are missing.")
        }
        let utxoJSON = String(decoding: try JSONEncoder().encode(utxo), as: UTF8.self)
        let delayDAA = try protectedVaultDelayDAA(vault)
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.buildProtectedVaultV2PendingSpendPSKB(utxoJSON, owner, recovery, destination, delayDAA, path, fee, scriptVersion);",
            arguments: [
                "utxoJSON": utxoJSON, "owner": owner, "recovery": recovery,
                "destination": committedDestination, "delayDAA": String(delayDAA),
                "path": path, "fee": String(feeSompi),
                "scriptVersion": vault.effectiveScriptVersion
            ], in: nil, contentWorld: .page
        )
        guard let signed = result as? String, !signed.isEmpty else { throw EngineError.invalidResponse }
        return signed
    }

    func deriveProtectedVaultPendingWithRecovery(
        vault: ProtectedVault,
        destination: String
    ) async throws -> ProtectedVaultPendingDescriptor {
        guard [2, 3, 4].contains(vault.effectiveScriptVersion) else {
            throw EngineError.javascript("Unsupported covenant version.")
        }
        try await ensureReady()
        guard let owner = vault.ownerPublicKey, let recovery = vault.recoveryAddress else {
            throw EngineError.javascript("Vault recovery rules are missing.")
        }
        let delayDAA = try protectedVaultDelayDAA(vault)
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.deriveProtectedVaultPendingWithRecovery(owner, destination, recovery, delayDAA, scriptVersion);",
            arguments: ["owner": owner, "destination": destination,
                        "recovery": recovery, "delayDAA": String(delayDAA),
                        "scriptVersion": vault.effectiveScriptVersion],
            in: nil, contentWorld: .page
        )
        guard let json = result as? [String: Any] else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(
            ProtectedVaultPendingDescriptor.self,
            from: JSONSerialization.data(withJSONObject: json)
        )
    }

    func protectedVaultDelayDAA(_ vault: ProtectedVault) throws -> UInt64 {
        guard (0...365).contains(vault.delayDays),
              (0...23).contains(vault.delayHours),
              (0...59).contains(vault.delayMinutes) else {
            throw EngineError.javascript("The saved vault delay is outside the supported range.")
        }
        let minutes = vault.delayDays * 1440 + vault.delayHours * 60 + vault.delayMinutes
        guard minutes > 0 else {
            throw EngineError.javascript("The vault security delay must be greater than zero.")
        }
        return UInt64(minutes) * 600
    }

    func signTestnet10VaultV2PSKB(
        _ wireHex: String,
        mnemonic: String,
        chain: Int,
        index: Int
    ) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.signTestnet10VaultV2PSKB(wireHex, mnemonic, chain, index);",
            arguments: ["wireHex": wireHex, "mnemonic": mnemonic,
                        "chain": chain, "index": index],
            in: nil, contentWorld: .page
        )
        guard let signed = result as? String, !signed.isEmpty else { throw EngineError.invalidResponse }
        return signed
    }

    func verifyProtectedVaultApprovedSignature(_ wireHex: String) async throws {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = window.kaspi.verifyProtectedVaultApprovedSignature(wireHex);
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: ["wireHex": wireHex], in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(
                response["error"] as? String ?? "The M5 vault signature could not be verified."
            )
        }
        guard response["value"] as? Bool == true else {
            throw EngineError.javascript("The M5 vault signature could not be verified.")
        }
    }

    func broadcastSignedPSKB(
        _ wireHex: String,
        nodeConfiguration: [String: Any]
    ) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.broadcastSignedPSKB(wireHex, nodeConfig);
                return { ok: true, value };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: ["wireHex": wireHex, "nodeConfig": nodeConfiguration],
            in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true else {
            throw EngineError.javascript(response["error"] as? String ?? "The node rejected the vault transaction.")
        }
        guard let txid = response["value"] as? String else { throw EngineError.invalidResponse }
        let normalized = txid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized.count == 64, normalized.allSatisfy(\.isHexDigit) else {
            throw EngineError.invalidResponse
        }
        return normalized
    }


    func prepareVaultSigningPSKB(_ wireHex: String, chain: UInt32, index: UInt32, network: KaspaNetwork, signingKpub: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try { return { value: window.kaspi.prepareVaultSigningPSKB(wireHex, chain, index, network, kpub) }; }
            catch (error) { return { error: String(error?.message ?? error) }; }
            """,
            arguments: ["wireHex": wireHex, "chain": chain, "index": index, "network": network.rawValue, "kpub": signingKpub],
            in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        if let error = response["error"] as? String { throw EngineError.javascript(error) }
        guard let wire = response["value"] as? String, wire.lowercased().hasPrefix("50534b42"),
              wire.count.isMultiple(of: 2), wire.allSatisfy(\.isHexDigit) else {
            throw EngineError.invalidResponse
        }
        return wire.lowercased()
    }

    func deriveVaultSigningPublicKey(kpub: String, chain: UInt32, index: UInt32) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.deriveVaultSigningPublicKey(kpub, chain, index);",
            arguments: ["kpub": kpub, "chain": chain, "index": index],
            in: nil, contentWorld: .page
        )
        guard let key = result as? String, key.count == 64, key.allSatisfy(\.isHexDigit) else {
            throw EngineError.invalidResponse
        }
        return key.lowercased()
    }

    func prepareNetworkSigningPSKB(_ wireHex: String, profile: WalletProfile, network: KaspaNetwork) async throws -> String {
        guard profile.network == network.rawValue else {
            throw EngineError.javascript("The signing account does not match the selected network.")
        }
        try await ensureReady()
        let wallet: [String: Any] = [
            "kpub": profile.kpub,
            "receive_addresses": profile.receiveAddresses,
            "change_addresses": profile.changeAddresses,
            "next_receive_index": profile.nextReceiveIndex,
            "next_change_index": profile.nextChangeIndex
        ]
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                return { ok: true, value: window.kaspi.prepareNetworkSigningPSKB(wireHex, wallet, signingNetwork) };
            } catch (error) {
                return { ok: false, error: String(error?.message ?? error) };
            }
            """,
            arguments: ["wireHex": wireHex, "wallet": wallet, "signingNetwork": network == .mainnet ? 0 : 1], in: nil, contentWorld: .page
        )
        guard let response = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard response["ok"] as? Bool == true, let value = response["value"] as? String else {
            throw EngineError.javascript(response["error"] as? String ?? "Could not prepare signing request.")
        }
        return value
    }

    func relayPSKBToKSPT(
        _ wireHex: String
    ) async throws -> String {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.relayPSKBToKSPT(wireHex);",
            arguments: [
                "wireHex": wireHex
            ],
            in: nil,
            contentWorld: .page
        )

        guard let relay = result as? String else {
            throw EngineError.invalidResponse
        }

        let normalized = relay.trimmingCharacters(
            in: .whitespacesAndNewlines
        )

        guard !normalized.isEmpty,
              normalized.count.isMultiple(of: 2),
              normalized.allSatisfy({ $0.isHexDigit })
        else {
            throw EngineError.javascript(
                "The compact KSPT relay was not valid hexadecimal."
            )
        }

        return normalized.lowercased()
    }


    func mergeSignedKSPTIntoPSKB(
        signedKSPTHex: String,
        originalPSKBHex: String
    ) async throws -> String {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.mergeSignedKSPTIntoPSKB(
                    signedKSPTHex,
                    originalPSKBHex
                );
                return { ok: true, value };
            } catch (error) {
                return {
                    ok: false,
                    error: error instanceof Error
                        ? `${error.name}: ${error.message}`
                        : String(error)
                };
            }
            """,
            arguments: [
                "signedKSPTHex": signedKSPTHex,
                "originalPSKBHex": originalPSKBHex
            ],
            in: nil,
            contentWorld: .page
        )

        guard let response = result as? [String: Any] else {
            throw EngineError.invalidResponse
        }

        guard response["ok"] as? Bool == true else {
            let detail = response["error"] as? String
                ?? "The M5 response could not be merged."
            throw EngineError.javascript("M5 merge failed: \(detail)")
        }

        guard let merged = response["value"] as? String else {
            throw EngineError.invalidResponse
        }

        return merged
    }

    func verifyAndMergeSignedKSPTIntoPSKB(
        signedKSPTHex: String,
        originalRelayKSPTHex: String,
        originalPSKBHex: String
    ) async throws -> String {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            """
            return window.kaspi.verifyAndMergeSignedKSPTIntoPSKB(
                signedKSPTHex,
                originalRelayKSPTHex,
                originalPSKBHex
            );
            """,
            arguments: [
                "signedKSPTHex": signedKSPTHex,
                "originalRelayKSPTHex": originalRelayKSPTHex,
                "originalPSKBHex": originalPSKBHex
            ],
            in: nil,
            contentWorld: .page
        )

        guard let responseJSON = result as? String,
              let responseData = responseJSON.data(using: .utf8),
              let response = try JSONSerialization.jsonObject(
                with: responseData
              ) as? [String: Any]
        else {
            throw EngineError.invalidResponse
        }

        if let message = response["error"] as? String {
            throw EngineError.javascript(message)
        }

        guard let merged = response["value"] as? String else {
            throw EngineError.invalidResponse
        }

        let normalized = merged.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !normalized.isEmpty,
              normalized.count.isMultiple(of: 2),
              normalized.allSatisfy({ $0.isHexDigit })
        else {
            throw EngineError.javascript(
                "Verified signed PSKB was not valid hexadecimal."
            )
        }
        return normalized.lowercased()
    }

    func finalizeAndBroadcastPSKB(
        _ wireHex: String,
        wsURL: String
    ) async throws -> String {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            """
            return window.kaspi.finalizeAndBroadcastPSKB(
                wireHex,
                wsURL
            );
            """,
            arguments: [
                "wireHex": wireHex,
                "wsURL": wsURL
            ],
            in: nil,
            contentWorld: .page
        )

        guard let transactionID = result as? String else {
            throw EngineError.invalidResponse
        }
        return transactionID
    }

    func broadcastSignedKSPT(
        signedKSPTHex: String,
        nodeConfiguration: [String: Any]
    ) async throws -> String {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.broadcastSignedKSPT(
                    signedKSPTHex,
                    nodeConfig
                );
                return { ok: true, value };
            } catch (error) {
                return {
                    ok: false,
                    error: error instanceof Error
                        ? `${error.name}: ${error.message}`
                        : String(error)
                };
            }
            """,
            arguments: [
                "signedKSPTHex": signedKSPTHex,
                "nodeConfig": nodeConfiguration
            ],
            in: nil,
            contentWorld: .page
        )

        guard let response = result as? [String: Any] else {
            throw EngineError.invalidResponse
        }

        guard response["ok"] as? Bool == true else {
            let detail = response["error"] as? String
                ?? "The Kaspa node rejected the transaction."
            throw EngineError.javascript(detail)
        }

        guard let txid = response["value"] as? String else {
            throw EngineError.invalidResponse
        }

        let normalizedTransactionID = txid
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard normalizedTransactionID.count == 64,
              normalizedTransactionID.allSatisfy(\.isHexDigit)
        else {
            throw NSError(
                domain: "KasSigner",
                code: -1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Broadcast returned an invalid transaction id."
                ]
            )
        }

        return normalizedTransactionID
    }


    func summarizePSKB(_ wireHex: String, network: KaspaNetwork = .mainnet) async throws -> PSKTSummary {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.summarizePSKB(wireHex, network);",
            arguments: [
                "wireHex": wireHex,
                "network": network.rawValue
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(PSKTSummary.self, from: data)
        } catch {
            throw EngineError.javascript(
                "Unable to decode PSKB summary: \(error.localizedDescription)"
            )
        }
    }

    func verifyStandardPSKBSignatures(_ wireHex: String) async throws {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.verifyStandardPSKBSignatures(
                    wireHex
                );
                return { ok: true, value };
            } catch (error) {
                return {
                    ok: false,
                    error: error instanceof Error
                        ? `${error.name}: ${error.message}`
                        : String(error)
                };
            }
            """,
            arguments: ["wireHex": wireHex],
            in: nil,
            contentWorld: .page
        )

        guard let response = result as? [String: Any] else {
            throw EngineError.invalidResponse
        }

        guard response["ok"] as? Bool == true else {
            let detail = response["error"] as? String
                ?? "The returned M5 signatures could not be checked."
            throw EngineError.javascript(
                "M5 signature verification failed: \(detail)"
            )
        }

        guard response["value"] as? Bool == true else {
            throw EngineError.javascript("The returned M5 signatures are invalid.")
        }
    }

    func importM5Account(_ value: String, format: WalletAddressFormat, network: KaspaNetwork) async throws -> WalletImportResult {
        let key = try KpubQRPayload.importKey(value, format: format, network: network)
        if format == .standard {
            do {
                return try await importKpub(key, network: network)
            } catch EngineError.javascript(_) where network == .mainnet {
                throw KpubQRPayloadError.invalidMainnetP2PKKey
            }
        }

        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try { return { ok: true, value: window.kaspi.kip22PublicWallet(key, network) }; }
            catch (error) { return { ok: false, error: String(error?.message ?? error) }; }
            """,
            arguments: ["key": key, "network": network.rawValue], in: nil, contentWorld: .page)
        guard let envelope = result as? [String: Any] else { throw EngineError.invalidResponse }
        guard envelope["ok"] as? Bool == true else {
            throw EngineError.javascript(envelope["error"] as? String ?? "The KIP-22 account is invalid.")
        }
        guard let raw = envelope["value"] as? String else { throw EngineError.invalidResponse }
        return try JSONDecoder().decode(WalletImportResult.self, from: Data(raw.utf8))
    }

    func kip22HardwareRequest(_ wire: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.kip22HardwareRequest(wire);",
            arguments: ["wire": wire], in: nil, contentWorld: .page)
        guard let relay = result as? String else { throw EngineError.invalidResponse }
        return relay
    }

    func mergeKip22Hardware(_ wire: String, signed: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.kip22MergeHardware(wire, signed);",
            arguments: ["wire": wire, "signed": signed], in: nil, contentWorld: .page)
        guard let merged = result as? String else { throw EngineError.invalidResponse }
        return merged
    }

    func signKip22PSKB(_ wire: String, mnemonic: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return window.kaspi.kip22Sign(wire, mnemonic);",
            arguments: ["wire": wire, "mnemonic": mnemonic], in: nil, contentWorld: .page)
        guard let signed = result as? String else { throw EngineError.invalidResponse }
        return signed
    }

    func finalizeKip22PSKB(_ wire: String) async throws {
        try await ensureReady()
        _ = try await webView.callAsyncJavaScript("return window.kaspi.kip22Finalize(wire);",
            arguments: ["wire": wire], in: nil, contentWorld: .page)
    }

    func broadcastKip22PSKB(_ wire: String, nodeConfiguration: [String: Any]) async throws -> String {
        guard let network = nodeConfiguration["network"] as? String, KaspaNetwork(rawValue: network) != nil else {
            throw EngineError.invalidResponse
        }
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript("return await window.kaspi.kip22Broadcast(wire, node);",
            arguments: ["wire": wire, "node": nodeConfiguration], in: nil, contentWorld: .page)
        guard let id = result as? String else { throw EngineError.invalidResponse }
        return id
    }

    func signTestnet10FundingPSKB(_ wireHex: String, mnemonic: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.signTestnet10FundingPSKB(wireHex, mnemonic);",
            arguments: ["wireHex": wireHex, "mnemonic": mnemonic],
            in: nil,
            contentWorld: .page
        )
        guard let signed = result as? String, !signed.isEmpty else {
            throw EngineError.invalidResponse
        }
        return signed
    }

    func finalizeSignedPSKB(_ wireHex: String) async throws -> String {
        try await ensureReady()
        let result = try await webView.callAsyncJavaScript(
            """
            try {
                const value = await window.kaspi.finalizeSignedPSKB(wireHex);
                return { ok: true, value };
            } catch (error) {
                return {
                    ok: false,
                    error: error instanceof Error
                        ? `${error.name}: ${error.message}`
                        : String(error)
                };
            }
            """,
            arguments: ["wireHex": wireHex],
            in: nil,
            contentWorld: .page
        )

        guard let response = result as? [String: Any] else {
            throw EngineError.invalidResponse
        }

        guard response["ok"] as? Bool == true else {
            let detail = response["error"] as? String
                ?? "The signed transaction could not be finalized."
            throw EngineError.javascript(
                "Signed transaction finalization failed: \(detail)"
            )
        }

        guard let finalized = response["value"] as? String,
              !finalized.isEmpty,
              finalized.count.isMultiple(of: 2),
              finalized.allSatisfy(\.isHexDigit)
        else {
            throw EngineError.invalidResponse
        }
        return finalized.lowercased()
    }


    func generateQRFrames(
        from verifiedPSKB: String
    ) async throws -> [KasSeeQRFrame] {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.generateQRFrames(pskb);",
            arguments: [
                "pskb": verifiedPSKB
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.javascript(
                "QR encoder did not return frame JSON."
            )
        }

        do {
            let frames = try JSONDecoder().decode(
                [KasSeeQRFrame].self,
                from: data
            )

            guard !frames.isEmpty,
                  frames.allSatisfy({
                      !$0.svg.isEmpty
                          && $0.frameNumber >= 0
                          && $0.totalFrames == frames.count
                  })
            else {
                throw EngineError.javascript(
                    "QR encoder returned invalid frames."
                )
            }

            return frames.sorted {
                $0.frameNumber < $1.frameNumber
            }
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.javascript(
                "QR frame JSON could not be decoded: "
                    + error.localizedDescription
            )
        }
    }
    private func deeplyUnwrapOptional(_ value: Any) -> Any? {
        var current: Any = value

        while true {
            let mirror = Mirror(reflecting: current)

            guard mirror.displayStyle == .optional else {
                return current
            }

            guard let wrappedValue = mirror.children.first?.value else {
                return nil
            }

            current = wrappedValue
        }
    }



    private struct QRFrameDecodeResult: Decodable {
        let complete: Bool
        let payload: String?
        let jsError: String?
    }

    func decodeQRFrame(
        _ frame: String
    ) async throws -> String? {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.decodeQRFrame(frame);",
            arguments: [
                "frame": frame
            ],
            in: nil,
            contentWorld: .page
        )

        guard let result,
              let unwrapped = deeplyUnwrapOptional(result),
              let json = unwrapped as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        let decoded: QRFrameDecodeResult

        do {
            decoded = try JSONDecoder().decode(
                QRFrameDecodeResult.self,
                from: data
            )
        } catch {
            throw EngineError.javascript(
                "QR decoder response could not be decoded: "
                    + error.localizedDescription
            )
        }

        if let jsError = decoded.jsError,
           !jsError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw EngineError.javascript(jsError)
        }

        guard decoded.complete,
              let payload = decoded.payload?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !payload.isEmpty
        else {
            return nil
        }

        return payload
    }

    func decoderProgress() async throws -> QRDecoderProgress {
        try await ensureReady()

        let result = try await webView.callAsyncJavaScript(
            "return JSON.stringify(window.kaspi.decoderProgress());",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )

        guard let result,
              let unwrapped = deeplyUnwrapOptional(result),
              let json = unwrapped as? String,
              let data = json.data(using: .utf8)
        else {
            throw EngineError.invalidResponse
        }

        do {
            return try JSONDecoder().decode(
                QRDecoderProgress.self,
                from: data
            )
        } catch {
            throw EngineError.javascript(
                "QR decoder progress could not be decoded: "
                    + error.localizedDescription
            )
        }
    }

    func resetQRDecoder() async throws {
        try await ensureReady()

        _ = try await webView.callAsyncJavaScript(
            "window.kaspi.resetQRDecoder();",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
    }

    func syncWallet(
        _ profile: WalletProfile,
        nodeConfiguration: [String: Any]
    ) async throws -> WalletSyncPayload {
        try await ensureReady()

        var wallet: [String: Any] = [
            "kpub": profile.kpub,
            "receive_addresses": profile.receiveAddresses,
            "change_addresses": profile.changeAddresses,
            "next_receive_index": profile.nextReceiveIndex,
            "next_change_index": profile.nextChangeIndex,
            "address_type": profile.isTangemWallet ? "ecdsa" : "schnorr"
        ]

        if profile.isKip22Wallet { wallet["address_type"] = "kip22" }
        let result = try await webView.callAsyncJavaScript(
            "return await window.kaspi.syncWallet(wallet, nodeConfig);",
            arguments: [
                "wallet": wallet,
                "nodeConfig": nodeConfiguration
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else { throw EngineError.invalidResponse }

        do {
            return try JSONDecoder().decode(WalletSyncPayload.self, from: data)
        } catch {
            throw EngineError.javascript("KasSigner-iOS sync response could not be decoded: \(error.localizedDescription)")
        }
    }

    func syncAddress(
        _ address: String,
        nodeConfiguration: [String: Any]
    ) async throws -> WalletSyncPayload {
        try await ensureReady()

        let wallet: [String: Any] = [
            "kpub": "",
            "receive_addresses": [address],
            "change_addresses": [],
            "next_receive_index": 0,
            "next_change_index": 0,
            "address_type": (address.hasPrefix("kaspatest:qy") || address.hasPrefix("kaspa:qy")) ? "ecdsa" : "schnorr"
        ]
        let result = try await webView.callAsyncJavaScript(
            "return await window.kaspi.syncWallet(wallet, nodeConfig);",
            arguments: ["wallet": wallet, "nodeConfig": nodeConfiguration],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else { throw EngineError.invalidResponse }

        do {
            return try JSONDecoder().decode(WalletSyncPayload.self, from: data)
        } catch {
            throw EngineError.javascript(
                "Vault balance response could not be decoded: \(error.localizedDescription)"
            )
        }
    }

    private var tangemAddressPools: [String: WalletImportResult] = [:]

    private func extendTangemAddresses(for profile: WalletProfile, receiveCount: Int, changeCount: Int) async throws -> WalletImportResult {
        try await ensureReady()
        let receiveTarget = profile.receiveAddresses.count + receiveCount
        let changeTarget = profile.changeAddresses.count + changeCount
        guard receiveTarget <= 10000, changeTarget <= 10000 else { throw EngineError.javascript("Address limit exceeded.") }
        let cached = tangemAddressPools[profile.kpub]
        let base = cached ?? WalletImportResult(kpub: profile.kpub, receiveAddresses: [], changeAddresses: [])
        let pool: WalletImportResult
        if base.receiveAddresses.count >= receiveTarget && base.changeAddresses.count >= changeTarget {
            pool = base
        } else {
            let wallet: [String: Any] = ["kpub": profile.kpub, "receive_addresses": base.receiveAddresses, "change_addresses": base.changeAddresses]
            let result = try await webView.callAsyncJavaScript(
                "return window.kaspi.tangemExtendAddresses(wallet, receiveCount, changeCount);",
                arguments: ["wallet": wallet, "receiveCount": max(0, receiveTarget - base.receiveAddresses.count),
                    "changeCount": max(0, changeTarget - base.changeAddresses.count)], in: nil, contentWorld: .page)
            guard let raw = result as? String else { throw EngineError.invalidResponse }
            pool = try JSONDecoder().decode(WalletImportResult.self, from: Data(raw.utf8))
        }
        let derived = WalletImportResult(kpub: pool.kpub, receiveAddresses: Array(pool.receiveAddresses.prefix(receiveTarget)),
            changeAddresses: Array(pool.changeAddresses.prefix(changeTarget)))
        try validateExtendedAddresses(derived, original: profile, receiveCount: receiveCount, changeCount: changeCount)
        tangemAddressPools[profile.kpub] = pool
        return derived
    }

    func extendAddresses(
        for profile: WalletProfile,
        receiveCount: Int = 20,
        changeCount: Int = 20
    ) async throws -> WalletImportResult {
        if profile.isKip22Wallet {
            guard profile.isMainnetKip22M5Wallet
                || (profile.network == KaspaNetwork.testnet10.rawValue && !profile.isTangemWallet) else {
                throw EngineError.invalidResponse
            }
            guard receiveCount >= 0, changeCount >= 0 else { throw EngineError.invalidResponse }
            try await ensureReady()
            let wallet: [String: Any] = ["kpub": profile.kpub, "receive_addresses": profile.receiveAddresses,
                "change_addresses": profile.changeAddresses, "next_receive_index": profile.nextReceiveIndex, "next_change_index": profile.nextChangeIndex]
            let result = try await webView.callAsyncJavaScript("return window.kaspi.kip22Extend(wallet, receive, change, network);",
                arguments: ["wallet": wallet, "receive": receiveCount, "change": changeCount, "network": profile.network], in: nil, contentWorld: .page)
            guard let raw = result as? String else { throw EngineError.invalidResponse }
            let derived = try JSONDecoder().decode(WalletImportResult.self, from: Data(raw.utf8))
            try validateExtendedAddresses(derived, original: profile, receiveCount: receiveCount, changeCount: changeCount)
            return derived
        }
        if profile.isTangemWallet {
            guard KaspaNetwork(rawValue: profile.network) != nil,
                  profile.tangem?.accountPath == TangemProofAccount.accountPath,
                  receiveCount >= 0, changeCount >= 0 else {
                throw EngineError.javascript("Unsupported Tangem account configuration.")
            }
            return try await extendTangemAddresses(for: profile, receiveCount: receiveCount, changeCount: changeCount)
        }
        try await ensureReady()

        let wallet: [String: Any] = [
            "kpub": profile.kpub,
            "receive_addresses": profile.receiveAddresses,
            "change_addresses": profile.changeAddresses,
            "next_receive_index": profile.nextReceiveIndex,
            "next_change_index": profile.nextChangeIndex
        ]

        let result = try await webView.callAsyncJavaScript(
            "return window.kaspi.extendAddresses(wallet, receiveCount, changeCount);",
            arguments: [
                "wallet": wallet,
                "receiveCount": receiveCount,
                "changeCount": changeCount
            ],
            in: nil,
            contentWorld: .page
        )

        guard let json = result as? String,
              let data = json.data(using: .utf8)
        else { throw EngineError.invalidResponse }

        do {
            let derived = try JSONDecoder().decode(WalletImportResult.self, from: data)
            try validateExtendedAddresses(
                derived,
                original: profile,
                receiveCount: receiveCount,
                changeCount: changeCount
            )
            return derived
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.javascript("KasSigner-iOS address derivation failed: \(error.localizedDescription)")
        }
    }

    private func ensureReady(timeoutSeconds: Double = 20) async throws {
        if isReady { return }

        startIfNeeded()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !isReady && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }

        guard isReady else { throw EngineError.notReady }
    }

    private func validateExtendedAddresses(
        _ derived: WalletImportResult,
        original: WalletProfile,
        receiveCount: Int,
        changeCount: Int
    ) throws {
        let expectedPrefix = original.network == KaspaNetwork.testnet10.rawValue
            ? "kaspatest:" : "kaspa:"
        guard derived.kpub == original.kpub else {
            throw EngineError.javascript("Derived wallet kpub did not match the selected account.")
        }
        guard derived.receiveAddresses.count == original.receiveAddresses.count + receiveCount,
              derived.changeAddresses.count == original.changeAddresses.count + changeCount
        else {
            throw EngineError.javascript("Derived address counts were not sequential.")
        }
        guard derived.receiveAddresses.starts(with: original.receiveAddresses),
              derived.changeAddresses.starts(with: original.changeAddresses)
        else {
            throw EngineError.javascript("Existing derived addresses changed unexpectedly.")
        }
        guard Set(derived.receiveAddresses).count == derived.receiveAddresses.count,
              Set(derived.changeAddresses).count == derived.changeAddresses.count,
              Set(derived.receiveAddresses).isDisjoint(with: Set(derived.changeAddresses)),
              derived.receiveAddresses.allSatisfy({ $0.hasPrefix(expectedPrefix) }),
              derived.changeAddresses.allSatisfy({ $0.hasPrefix(expectedPrefix) })
        else {
            throw EngineError.javascript("Derived addresses failed uniqueness or network validation.")
        }
    }

    private func loadEngine() {
        guard Bundle.main.url(
            forResource: "bridge",
            withExtension: "html",
            subdirectory: "Web"
        ) != nil else {
            statusText = "KasSigner resources missing"
            return
        }

        guard let url = URL(
            string:
                "\(KasSignerSchemeHandler.scheme)://engine/bridge.html"
                + "?load=\(bridgeLoadToken)"
        ) else {
            statusText = "KasSigner startup URL invalid"
            return
        }

        guard webView.url == nil, !webView.isLoading else { return }
        webView.load(
            URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData
            )
        )
    }
}

extension KasSignerEngine: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        didFail navigation: WKNavigation!,
        withError error: Error
    ) {
        isReady = false
        statusText = "KasSigner load failed: \(error.localizedDescription)"
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isReady = false
        statusText = "KasSigner startup failed: \(error.localizedDescription)"
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isReady = false
        statusText = "Restarting KasSigner…"
        webView.reload()
    }
}

extension KasSignerEngine: WKScriptMessageHandler {
    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard
            message.name == "kaspi",
            let body = message.body as? [String: Any],
            let event = body["event"] as? String
        else {
            return
        }

        switch event {
        case "ready":
            isReady = true
            statusText = "KasSigner"
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.setRuntimeActive(self.desiredRuntimeActive)
            }

        case "status":
            if let text = body["message"] as? String {
                statusText = text
            }

        case "error":
            isReady = false
            statusText = (body["message"] as? String)
                ?? "KasSigner failed to start"

        case "rpc_notifications":
            if KaspaLiveRPCService.containsWalletNotification(body["notifications"]) {
                rpcNotificationVersion &+= 1
            }

        default:
            break
        }
    }
}

private final class KasSignerSchemeHandler:
    NSObject,
    WKURLSchemeHandler,
    @unchecked Sendable
{
    static let scheme = "kassigner"

    func webView(
        _ webView: WKWebView,
        start urlSchemeTask: WKURLSchemeTask
    ) {
        guard
            let requestURL = urlSchemeTask.request.url,
            requestURL.scheme == Self.scheme,
            requestURL.host == "engine"
        else {
            fail(
                urlSchemeTask,
                code: .badURL,
                message: "Invalid KasSigner resource URL."
            )
            return
        }

        let relativePath = requestURL.path
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard
            !relativePath.isEmpty,
            !relativePath.contains(".."),
            let resourceRoot = Bundle.main.resourceURL?
                .appendingPathComponent("Web", isDirectory: true)
        else {
            fail(
                urlSchemeTask,
                code: .fileDoesNotExist,
                message: "KasSigner resource path is invalid."
            )
            return
        }

        let fileURL = resourceRoot.appendingPathComponent(relativePath)

        guard
            fileURL.standardizedFileURL.path.hasPrefix(
                resourceRoot.standardizedFileURL.path
            ),
            FileManager.default.fileExists(atPath: fileURL.path)
        else {
            fail(
                urlSchemeTask,
                code: .fileDoesNotExist,
                message: "KasSigner resource was not found: \(relativePath)"
            )
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)

            let response = URLResponse(
                url: requestURL,
                mimeType: mimeType(for: fileURL.pathExtension),
                expectedContentLength: data.count,
                textEncodingName: isText(fileURL.pathExtension)
                    ? "utf-8"
                    : nil
            )

            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    func webView(
        _ webView: WKWebView,
        stop urlSchemeTask: WKURLSchemeTask
    ) {}

    private func fail(
        _ task: WKURLSchemeTask,
        code: URLError.Code,
        message: String
    ) {
        task.didFailWithError(
            NSError(
                domain: NSURLErrorDomain,
                code: code.rawValue,
                userInfo: [NSLocalizedDescriptionKey: message]
            )
        )
    }

    private func mimeType(for extensionName: String) -> String {
        switch extensionName.lowercased() {
        case "html":
            return "text/html"
        case "js":
            return "text/javascript"
        case "wasm":
            return "application/wasm"
        case "json":
            return "application/json"
        case "css":
            return "text/css"
        default:
            return "application/octet-stream"
        }
    }

    private func isText(_ extensionName: String) -> Bool {
        ["html", "js", "json", "css"].contains(
            extensionName.lowercased()
        )
    }
}
