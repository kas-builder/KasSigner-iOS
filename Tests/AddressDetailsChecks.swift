// Host-only checks of production metadata decoding and cached UTXO totals.
import Foundation

@main struct AddressDetailsChecks {
    struct Vector: Encodable { let address: String; let type: String; let script: String }
    static func main() throws {
        let addresses = try JSONDecoder().decode([String].self,
            from: Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/AddressQRScan.json")))
        var vectors: [Vector] = []
        let expectedTypes = ["P2PK", "P2PK", "P2PK · ECDSA", "P2PK · ECDSA", "P2SH", "P2SH"]
        for (i,address) in addresses.enumerated() {
            guard let decoded = AddressDetailsData.decode(address) else { fatalError("Valid fixture rejected") }
            precondition(decoded.type == expectedTypes[i % 6])
            let network: KaspaNetwork = address.hasPrefix("kaspatest:") ? .testnet10 : .mainnet
            precondition(AddressDetailsData.address(for: decoded.script, network: network) == address)
            let kip22 = AddressDetailsData.summary(address: address, utxos: nil, isKip22: true)
            precondition(kip22.type == (decoded.type == "P2SH" ? "P2SH (KIP-22)" : decoded.type))
            vectors.append(Vector(address: address,type: decoded.type,
                script: decoded.script.map { String(format: "%02x",$0) }.joined()))
            let unrelated = AddressDetailsData.decode(addresses[(i + 1) % addresses.count])!.script
            let outputs = [
                WalletUTXO(txID: "a",index: 0,amount: 125000000,scriptPublicKey: decoded.script,
                           blockDAAScore: 1,covenantID: nil),
                WalletUTXO(txID: "b",index: 0,amount: 75000000,scriptPublicKey: decoded.script,
                           blockDAAScore: 1,covenantID: nil),
                WalletUTXO(txID: "other",index: 0,amount: 999000000,scriptPublicKey: unrelated,
                           blockDAAScore: 1,covenantID: nil,derivationChain: "receive",derivationIndex: 0)
            ]
            precondition(outputs[0].outputTypeLabel == (decoded.type == "P2SH" ? "P2SH" : "P2PK"))
            let summary = AddressDetailsData.summary(address: address,utxos: outputs)
            precondition(summary.balanceSompi == 200000000 && summary.utxoCount == 2)
            let empty = AddressDetailsData.summary(address: address,utxos: [])
            precondition(empty.balanceSompi == 0 && empty.utxoCount == 0)
            let unavailable = AddressDetailsData.summary(address: address,utxos: nil)
            precondition(unavailable.type == decoded.type && unavailable.balanceSompi == nil && unavailable.utxoCount == nil)
            var overflowOutputs = outputs
            overflowOutputs[0] = WalletUTXO(txID:"max",index:0,amount:UInt64.max,
                scriptPublicKey:decoded.script,blockDAAScore:1,covenantID:nil)
            precondition(AddressDetailsData.summary(address:address,utxos:overflowOutputs).balanceSompi == nil)
        }
        let payload = [UInt8](repeating: 0x42, count: 32)
        let unrecognized: [[UInt8]] = [
            [], [0x20] + payload, [0x20] + payload + [0x87],
            [0xaa, 0x21] + payload + [0x87], [0xaa, 0x20] + payload + [0xac],
            [0xaa, 0x20] + payload + [0x87, 0x00], [0x21] + payload + [0xab]
        ]
        for script in unrecognized {
            let output = WalletUTXO(txID: "unknown", index: 0, amount: 1, scriptPublicKey: script,
                blockDAAScore: 1, covenantID: nil)
            precondition(output.outputTypeLabel == "Unknown")
            precondition(AddressDetailsData.address(for: script, network: .mainnet) == nil)
            precondition(AddressDetailsData.address(for: script, network: .testnet10) == nil)
        }
        let output = { (script: [UInt8]) in
            WalletUTXO(txID: "summary", index: 0, amount: 1, scriptPublicKey: script,
                blockDAAScore: 1, covenantID: nil)
        }
        let p2pk = output([0x20] + payload + [0xac])
        let p2sh = output([0xaa, 0x20] + payload + [0x87])
        let unknown = output([])
        precondition(WalletUTXO.outputTypeSummary(for: []) == nil)
        precondition(WalletUTXO.outputTypeSummary(for: [p2pk, p2pk]) == "P2PK")
        precondition(WalletUTXO.outputTypeSummary(for: [p2sh, p2sh]) == "P2SH")
        precondition(WalletUTXO.outputTypeSummary(for: [p2pk, p2sh]) == "Mixed")
        precondition(WalletUTXO.outputTypeSummary(for: [p2pk, unknown]) == "Unknown")
        precondition(WalletUTXO.outputTypeSummary(for: [unknown, p2pk, p2sh]) == "Mixed")
        let first = addresses[0]
        let invalid = String(first.dropLast()) + (first.last == "q" ? "p" : "q")
        for value in [invalid,"",String(repeating:"q",count:121),"kaspa:invalid",first.uppercased()] {
            precondition(AddressDetailsData.decode(value) == nil)
            precondition(AddressDetailsData.summary(address:value,utxos:[]).utxoCount == nil)
        }
        if CommandLine.arguments.count > 1 {
            try JSONEncoder().encode(vectors).write(to: URL(fileURLWithPath:CommandLine.arguments[1]))
        }
        print("Passed 12 address fixtures, exact script matching, per-address balances/counts, empty versus unavailable snapshots, overflow, invalid checksums")
    }
}
