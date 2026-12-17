// Host-only checks of the production QR renderer. No simulator or network calls.
import Foundation
import CoreImage.CIFilterBuiltins
import Vision

@main struct AddressQRCodeChecks {
    static func main() throws {
        let fixturePath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Tests/Fixtures/AddressQRScan.json"
        let payloads = try JSONDecoder().decode([String].self,
            from: Data(contentsOf: URL(fileURLWithPath: fixturePath)))
        let context = CIContext()
        var count = 0
        for payload in payloads {
            guard let qr = AddressQRCodeRendering.image(for: payload) else { fatalError("QR generation failed") }
            let original = CIFilter.qrCodeGenerator()
            original.message = Data(payload.utf8)
            original.correctionLevel = "M"
            precondition(qr.extent == original.outputImage!.extent, "QR must retain its original bounds without added margins")
            for width in [240, 284, 304] {
                let scaled = qr.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / qr.extent.width,
                                                                 y: CGFloat(width) / qr.extent.height))
                for gray in [false, true] {
                    let rendered: CIImage
                    if gray {
                        let controls = CIFilter.colorControls()
                        controls.inputImage = scaled
                        controls.saturation = 0
                        rendered = controls.outputImage!
                    } else {
                        rendered = scaled
                    }
                    guard let image = context.createCGImage(rendered, from: rendered.extent) else {
                        fatalError("QR rendering failed")
                    }
                    let request = VNDetectBarcodesRequest()
                    request.symbologies = [.qr]
                    try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                    precondition(request.results?.contains { $0.payloadStringValue == payload } == true,
                                 "QR did not decode exactly at width \(width), grayscale \(gray)")
                    count += 1
                }
            }
        }
        precondition(AddressQRCodeRendering.image(for: "") == nil)
        precondition(AddressQRSwipe.destination(from: 1, count: 3, horizontal: -70, vertical: 5) == 2)
        precondition(AddressQRSwipe.destination(from: 1, count: 3, horizontal: 70, vertical: 5) == 0)
        precondition(AddressQRSwipe.destination(from: 0, count: 3, horizontal: 70, vertical: 0) == nil)
        precondition(AddressQRSwipe.destination(from: 2, count: 3, horizontal: -70, vertical: 0) == nil)
        precondition(AddressQRSwipe.destination(from: 1, count: 3, horizontal: 20, vertical: 0) == nil)
        precondition(AddressQRSwipe.destination(from: 1, count: 3, horizontal: 50, vertical: 90) == nil)
        precondition(AddressQRSwipe.destination(from: 0, count: 0, horizontal: -70, vertical: 0) == nil)
        print("Passed \(count) exact QR decodes across both networks, receive/change fixtures, P2PK/ECDSA/P2SH, three sizes and color/grayscale; swipe directions, thresholds and boundaries passed")
    }
}
