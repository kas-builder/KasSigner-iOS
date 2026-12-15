import XCTest
import CryptoKit
import TangemSdk
@testable import KasSigner

final class TangemProofTests: XCTestCase {
    private func bytes(_ hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return UInt8(hex[start..<hex.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    func testSignatureVerificationUsesExactDigestAndKey() throws {
        // Publicly known scalar-one fixture, not card or user key material.
        let secret = Data(repeating: 0, count: 31) + Data([1])
        let key = bytes("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798")
        let otherKey = bytes("02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5")
        let message = Data("KasSigner synthetic signature test".utf8)
        let digest = Data(SHA256.hash(data: message))
        let signature = try Secp256k1Utils().sign(message, with: secret)
        XCTAssertTrue(try TangemProofAccount.verifyTestSignature(signature, publicKey: key, hash: digest))
        XCTAssertFalse(try TangemProofAccount.verifyTestSignature(signature, publicKey: otherKey, hash: digest))
        XCTAssertFalse(try TangemProofAccount.verifyTestSignature(signature, publicKey: key, hash: Data(repeating: 0, count: 32)))
        XCTAssertFalse(try TangemProofAccount.verifyTestSignature(signature.dropLast(), publicKey: key, hash: digest))
        XCTAssertFalse(try TangemProofAccount.verifyTestSignature(signature, publicKey: key, hash: digest.dropLast()))
    }

    @MainActor
    func testMainnetAccountKeepsCardKeysAndUsesMainnetAddresses() throws {
        let key = try ExtendedPublicKey(publicKey: bytes("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"),
            chainCode: Data(repeating: 0x42, count: 32), depth: 3,
            parentFingerprint: Data(repeating: 0, count: 4), childNumber: 0x80000000)
        let exported = try key.serialize(for: .mainnet)
        let mainKey = try TangemAccountSetup.canonicalKey(exported, network: .mainnet)
        let testKey = try TangemAccountSetup.canonicalKey(exported, network: .testnet10)
        XCTAssertTrue(mainKey.hasPrefix("kpub"))
        XCTAssertTrue(testKey.hasPrefix("ktub"))
        let main = try TangemProofAccount(text: mainKey, network: .mainnet)
        let test = try TangemProofAccount(text: testKey, network: .testnet10)
        XCTAssertEqual(try main.child(1), try test.child(1))
        XCTAssertTrue(try main.address(chain: 1, index: 1).hasPrefix("kaspa:qy"))
        XCTAssertTrue(try test.address(chain: 1, index: 1).hasPrefix("kaspatest:qy"))
    }

    @MainActor
    func testAccountImportCanonicalizationAndBothAddressBranches() throws {
        let key = try ExtendedPublicKey(
            publicKey: bytes("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"),
            chainCode: Data(repeating: 0x42, count: 32), depth: 3,
            parentFingerprint: Data(repeating: 0, count: 4), childNumber: 0x80000000)
        let xpub = try key.serialize(for: .mainnet)
        let tpub = try key.serialize(for: .testnet)
        let canonical = try TangemAccountSetup.canonicalKey(xpub)
        XCTAssertTrue(canonical.hasPrefix("ktub"))
        XCTAssertEqual(canonical, try TangemAccountSetup.canonicalKey(tpub))
        let original = try TangemProofAccount(text: xpub, network: .testnet10)
        let imported = try TangemProofAccount(text: canonical, network: .testnet10)
        let pool = try imported.walletData(receiveCount: 20, changeCount: 20, canonicalKey: canonical)
        let expanded = try imported.walletData(receiveCount: 40, changeCount: 40, canonicalKey: canonical)
        XCTAssertTrue(expanded.receiveAddresses.starts(with: pool.receiveAddresses))
        XCTAssertTrue(expanded.changeAddresses.starts(with: pool.changeAddresses))
        XCTAssertEqual(Set(expanded.receiveAddresses + expanded.changeAddresses).count, 80)
        for i in 0...2 { XCTAssertEqual(pool.receiveAddresses[i], try original.address(UInt32(i))) }
        XCTAssertTrue((pool.receiveAddresses + pool.changeAddresses).allSatisfy { $0.hasPrefix("kaspatest:qy") })
        XCTAssertThrowsError(try imported.walletData(receiveCount: -1, changeCount: 20, canonicalKey: canonical))
    }

    func testDefaultAccountGeneratesDistinctECDSAChildren() throws {
        let key = try ExtendedPublicKey(
            publicKey: bytes("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798"),
            chainCode: Data(repeating: 0x42, count: 32), depth: 3,
            parentFingerprint: Data(repeating: 0, count: 4), childNumber: 0x80000000)
        let account = try TangemProofAccount(text: key.serialize(for: .mainnet), network: .mainnet)
        let one = try account.child(1)
        let two = try account.child(2)
        XCTAssertNotEqual(one.publicKey, two.publicKey)
        XCTAssertNotEqual(try account.address(1), try account.address(2))
        XCTAssertTrue(try account.address(1).hasPrefix("kaspa:qyp"))
    }
}
