// Host-only command generation check. Does not install or start the backend.
import Foundation
import CoreImage.CIFilterBuiltins
import Vision

enum KaspaNetwork: String { case mainnet; case testnet10 = "testnet-10" }

@main struct NotificationBackendSetupChecks {
    private static func utf8String(_ data: Data) throws -> String {
        guard let string = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return string
    }

    @MainActor static func main() throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let output = URL(fileURLWithPath: CommandLine.arguments[2])
        let command = try NotificationBackendInstaller.command(directory: source)
        precondition(command.hasPrefix("python3 -c '"))
        precondition(command.utf8.count < 100_000)
        precondition(!command.contains("pi4@") && !command.contains("/Users/"))
        try command.write(to: output, atomically: true, encoding: .utf8)
        if CommandLine.arguments.count > 3 {
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
            let code = try utf8String(data)
            let parsed = try NotificationBackendClient.decodePairingCode(code)
            precondition(parsed.service == "kassigner-notifications")
            let filter = CIFilter.qrCodeGenerator()
            filter.message = data
            filter.correctionLevel = "M"
            let qr = filter.outputImage!
            let padded = qr.composited(over: CIImage(color: .white).cropped(to: qr.extent.insetBy(dx: -4, dy: -4)))
            let image = CIContext().createCGImage(padded.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
                from: padded.extent.applying(CGAffineTransform(scaleX: 8, y: 8)))!
            let request = VNDetectBarcodesRequest()
            request.symbologies = [.qr]
            try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
            precondition(request.results?.first?.payloadStringValue == code)
            let scanned = try NotificationBackendClient.decodePairingCode(request.results!.first!.payloadStringValue!)
            precondition(scanned.token == parsed.token && scanned.url == parsed.url)
            let normalized = try NotificationBackendClient.normalizedScannedPairingCode(code)
            precondition(normalized == code)
            let binary = "KSBIN:" + data.map { String(format:"%02x",$0) }.joined()
            let normalizedBinary = try NotificationBackendClient.normalizedScannedPairingCode(binary)
            precondition(normalizedBinary == code)
            for invalid in ["kaspa:not-a-pairing-code", "KSBIN:0", "KSBIN:zz", "KSBIN:ff", "{}"] {
                do {
                    _ = try NotificationBackendClient.normalizedScannedPairingCode(invalid)
                    preconditionFailure("An invalid QR must not dismiss the setup scanner")
                } catch {}
            }
            var wrong = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            wrong["service"] = "unrelated-service"
            do {
                _ = try NotificationBackendClient.decodePairingCode(try utf8String(JSONSerialization.data(withJSONObject: wrong)))
                preconditionFailure("Unrelated QR payload must be rejected")
            } catch {}
            print("Passed generated backend pairing payload → QR → native Vision scanner → production app decoder")
        }
        print("Passed self-contained backend command generation (no account-specific paths or login)")
    }
}
