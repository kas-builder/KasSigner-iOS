// Run on macOS; no simulator or card required. All keys are public synthetic fixtures.
import Foundation
import CryptoKit

@main
struct TangemProofCodecChecks {
    static func main() throws {
        var checks = 0
        func check(_ condition: Bool, _ name: String) {
            precondition(condition, name)
            checks += 1
        }
        func rejects(_ name: String, _ operation: () throws -> Void) {
            do { try operation(); preconditionFailure("Accepted: " + name) }
            catch { checks += 1 }
        }
        let xpub = "xpub6BemYiVNp19a1UhrSWPiwkbELNLee2vyUN6idsfMrHpWSYTH9VSoW13Fh44dfbngBYyJPL68N3eg2KRgW8kiiwg8GmpEHScaBvMmGa81QYo"
        let kpub = "kpub2HfbtiSP1pdoovQSSCxEShTCGkbHLb2zV1r5F8vjJDHwoLgY7bU43F9bSaZbghwdHsZdPcwQr7Q5Qt4usmnZA7UurhT9GWniwDc2biJhZpR"
        let tpub = "tpubDC2Q4xK4XH72HGththNp9fvbfVSJdRS31zh1zRiWCCaQBq7zDiHteSi5w69RC6juyTWCzubzu9UiiVvHtzbxcP8RLNZXxyGomsxB2bovDb5"
        let xprv = "xprv9xfR9CxUydbGnzdPLUriaceVnLWAEaD879B7qVFkHxHXZk88bx8YxCimqrvMaRe5mpXJUsyChHuDQsstcUGAy65xkmVrS7oXG4UXWZd494b"
        let accountOne = "xpub6BemYiVNp19a42XpyU9oxHfCH7uBNvmhQuMc8QTrdeHt2cgBVDRxsokSyHvDeoJbpTMPvwGeH2HU4vPEy3t1vEpqPCJ3jcQd2UnznA1cmci"
        let addressLevel = "xpub6FR3GHXREcVZj1xnWVKFa27uvpAY3V9scAMXPbQhCAYKJNLuE4TV5NCTCCcK9Ubc4wqbfU1Yt84oPGQJErHJqmszS5U5g7CyqP2fNdJdK8Z"
        let payload = try TangemProofCodec.accountPayload(xpub, testnet: false)
        check(payload.count == 78, "Payload length")
        check(Array(payload[13..<78]) == Array(try TangemProofCodec.accountPayload(kpub, testnet: false)[13..<78]), "xpub/kpub descendants preserved")
        check(try TangemProofCodec.accountPayload(tpub, testnet: true).count == 78, "Testnet export")
        rejects("wrong network") { _ = try TangemProofCodec.accountPayload(tpub, testnet: false) }
        rejects("private version") { _ = try TangemProofCodec.accountPayload(xprv, testnet: false) }
        rejects("account one") { _ = try TangemProofCodec.accountPayload(accountOne, testnet: false) }
        rejects("address-level export") { _ = try TangemProofCodec.accountPayload(addressLevel, testnet: false) }
        rejects("master export") { _ = try TangemProofCodec.accountPayload("xpub661MyMwAqRbcFtXgS5sYJABqqG9YLmC4Q1Rdap9gSE8NqtwybGhePY2gZ29ESFjqJoCu1Rupje8YtGqsefD265TMg7usUDFdp6W1EGMcet8", testnet: false) }
        rejects("bad checksum") { _ = try TangemProofCodec.accountPayload(String(xpub.dropLast()) + (xpub.last == "1" ? "2" : "1"), testnet: false) }
        rejects("invalid alphabet") { _ = try TangemProofCodec.accountPayload(String(repeating: "0", count: 111), testnet: false) }
        rejects("oversize") { _ = try TangemProofCodec.accountPayload(String(repeating: "1", count: 10000), testnet: false) }
        rejects("empty") { _ = try TangemProofCodec.accountPayload("", testnet: false) }
        check(try TangemProofCodec.accountPayload("  " + xpub + "\n", testnet: false) == payload, "Trim import whitespace")
        // Tangem's KaspaAddressTests.swift public test vector.
        let publicKey = Data([0x02,0xf1,0xd3,0x78,0x05,0x46,0xda,0x20,0x72,0x8e,0xa8,0xa1,0xf5,0xe5,0xe5,0x1b,0x84,0x38,0x00,0x2c,0xd7,0xc8,0x38,0x2a,0xaf,0xa7,0xdd,0xf6,0x80,0xe1,0x25,0x57,0xe4])
        check(try TangemProofCodec.address(publicKey: publicKey, prefix: "kaspa") == "kaspa:qyp0r5mcq4rd5grj3652ra09u5dcgwqq9ntuswp247nama5quyj40eq03sc2dkx", "Tangem ECDSA address vector")
        let testAddress = try TangemProofCodec.address(publicKey: publicKey, prefix: "kaspatest")
        check(testAddress.hasPrefix("kaspatest:qyp"), "Testnet encoding")
        rejects("x-only key") { _ = try TangemProofCodec.address(publicKey: publicKey.dropFirst(), prefix: "kaspa") }
        let a = try TangemProofCodec.challenge(publicKey: publicKey, path: "m/44'/111111'/0'/0/1")
        let b = try TangemProofCodec.challenge(publicKey: publicKey, path: "m/44'/111111'/0'/0/1")
        check(a.count == 32 && b.count == 32 && a != b, "Fresh 32-byte challenges")
        print("Passed \(checks) Tangem codec checks")
    }
}
