import CoreGraphics
import Foundation
import Vision
import VisitAdvisorKit

/// Finds separate objects in a frame with Apple Vision (objectness saliency),
/// on device. Boxes are square in the (square) frame, padded slightly, and use
/// top-left normalized coordinates like the server's regions.
enum ObjectRegions {
    static let maximum = 3
    /// Ignore specks and near-whole-frame boxes (the whole frame is scored anyway).
    static let minimumArea: Float = 0.02
    static let maximumArea: Float = 0.80
    static let padding: Float = 0.10

    static func find(in frame: RGBImage) -> [NormalizedBox] {
        guard let image = cgImage(frame) else { return [] }
        let request = VNGenerateObjectnessBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let objects = (request.results?.first as? VNSaliencyImageObservation)?.salientObjects
        else { return [] }
        return objects
            .sorted { $0.confidence > $1.confidence }
            .compactMap { box($0.boundingBox) }
            .prefix(maximum)
            .map { $0 }
    }

    /// Vision's bottom-left rect → padded square, shifted inside the frame.
    private static func box(_ rect: CGRect) -> NormalizedBox? {
        let width = Float(rect.width), height = Float(rect.height)
        let area = width * height
        guard area >= minimumArea, area <= maximumArea else { return nil }
        let side = min(1, max(width, height) * (1 + 2 * padding))
        let centreX = Float(rect.midX), centreY = 1 - Float(rect.midY)
        let x0 = min(max(0, centreX - side / 2), 1 - side)
        let y0 = min(max(0, centreY - side / 2), 1 - side)
        let box = NormalizedBox(x0: x0, y0: y0, x1: x0 + side, y1: y0 + side)
        return box.isValid ? box : nil
    }

    private static func cgImage(_ frame: RGBImage) -> CGImage? {
        guard let provider = CGDataProvider(data: Data(frame.pixels) as CFData) else { return nil }
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 24,
                       bytesPerRow: frame.width * 3, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
