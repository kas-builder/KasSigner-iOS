import Foundation
import CryptoKit
import Security

enum TangemProofError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

// Encoding only. This does not change the ordinary Schnorr wallet importer.
enum TangemProofCodec {
    static func extendedKeyPayload(_ value: String) throws -> [UInt8] {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        guard (100...120).contains(text.count) else { throw invalidKey }
        var bytes = [Int]()
        for character in text {
            guard let digit = alphabet.firstIndex(of: character) else { throw invalidKey }
            var carry = digit
            for i in bytes.indices { carry += bytes[i] * 58; bytes[i] = carry & 255; carry >>= 8 }
            while carry > 0 { bytes.append(carry & 255); carry >>= 8 }
        }
        let decoded = Array(repeating: UInt8(0), count: text.prefix(while: { $0 == "1" }).count)
            + bytes.reversed().map(UInt8.init)
        guard decoded.count == 82 else { throw invalidKey }
        let body = Array(decoded.prefix(78))
        let checksum = SHA256.hash(data: Data(SHA256.hash(data: Data(body))))
        guard decoded.suffix(4).elementsEqual(checksum.prefix(4)) else { throw invalidKey }
        return body
    }

    static func accountPayload(_ value: String, testnet: Bool) throws -> [UInt8] {
        let payload = try extendedKeyPayload(value)
        let mainVersions: [[UInt8]] = [[0x04, 0x88, 0xb2, 0x1e], [0x03, 0x8f, 0x33, 0x2e]]
        let versions = testnet ? mainVersions + [[0x04, 0x35, 0x87, 0xcf], [0x03, 0x90, 0xa2, 0x41]] : mainVersions
        guard versions.contains(Array(payload.prefix(4))), payload[4] == 3,
              Array(payload[9..<13]) == [0x80, 0, 0, 0],
              payload[45] == 2 || payload[45] == 3 else {
            throw TangemProofError.message("Use the account-0 Kaspa xpub from Tangem.")
        }
        return payload
    }

    private static var invalidKey: TangemProofError { .message("Invalid extended public key or checksum.") }

    static func address(publicKey: Data, prefix: String) throws -> String {
        guard publicKey.count == 33, publicKey.first == 2 || publicKey.first == 3 else {
            throw TangemProofError.message("Expected a compressed ECDSA public key.")
        }
        let alphabet = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        var values = [UInt8]()
        var accumulator: UInt32 = 0
        var bits = 0
        for byte in [UInt8(1)] + publicKey {
            accumulator = ((accumulator << 8) | UInt32(byte)) & 0xffff
            bits += 8
            while bits >= 5 { bits -= 5; values.append(UInt8((accumulator >> bits) & 31)) }
        }
        if bits > 0 { values.append(UInt8((accumulator << (5 - bits)) & 31)) }
        let generators: [UInt64] = [0x98f2bc8e61, 0x79b76d99e2, 0xf33e5fb3c4, 0xae2eabe2a8, 0x1e4f43e470]
        var checksum: UInt64 = 1
        for value in prefix.utf8.map({ $0 & 31 }) + [0] + values + Array(repeating: 0, count: 8) {
            let top = checksum >> 35
            checksum = ((checksum & 0x07ffffffff) << 5) ^ UInt64(value)
            for i in 0..<5 where (top >> i) & 1 != 0 { checksum ^= generators[i] }
        }
        checksum ^= 1
        let suffix = (0..<8).map { UInt8((checksum >> (5 * (7 - $0))) & 31) }
        return prefix + ":" + String((values + suffix).map { alphabet[Int($0)] })
    }

    static func challenge(publicKey: Data, path: String) throws -> Data {
        var nonce = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else {
            throw TangemProofError.message("Unable to generate test challenge.")
        }
        // An app-generated, domain-separated challenge, never a supplied transaction hash.
        return Data(SHA256.hash(data: Data("KasSigner/Tangem/ProofOfPossession/v1\u{0}\(path)\u{0}".utf8) + publicKey + nonce))
    }

}
