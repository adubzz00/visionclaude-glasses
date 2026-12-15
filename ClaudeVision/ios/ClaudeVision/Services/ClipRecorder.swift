import AVFoundation
import UIKit

/// Turns glasses camera frames into a short MP4 (no sound).
/// Frames are added as they arrive; `finish()` closes the file and returns its address.
final class ClipRecorder {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let startedAt = Date()
    private var lastSeconds: Double = -1
    private(set) var frames = 0
    let url: URL
    let size: CGSize

    init?(firstFrame: UIImage) {
        // Even pixel sizes; keep clips small (longest side at most 1280).
        let px = CGSize(width: firstFrame.size.width * firstFrame.scale, height: firstFrame.size.height * firstFrame.scale)
        let scale = min(1, 1280 / max(px.width, px.height))
        size = CGSize(width: floor(px.width * scale / 2) * 2, height: floor(px.height * scale / 2) * 2)
        guard size.width >= 64, size.height >= 64 else { return nil }
        url = FileManager.default.temporaryDirectory.appendingPathComponent("clip-\(UUID().uuidString).mp4")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return nil }
        writer = w
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        guard writer.canAdd(input) else { return nil }
        writer.add(input)
        guard writer.startWriting() else { return nil }
        writer.startSession(atSourceTime: .zero)
        append(firstFrame)
    }

    func append(_ image: UIImage) {
        let seconds = Date().timeIntervalSince(startedAt)
        guard seconds > lastSeconds, input.isReadyForMoreMediaData,
              let pool = adaptor.pixelBufferPool, let cg = image.cgImage else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let pb = buffer else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: Int(size.width), height: Int(size.height),
                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) {
            ctx.draw(cg, in: CGRect(origin: .zero, size: size))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        if adaptor.append(pb, withPresentationTime: CMTime(seconds: seconds, preferredTimescale: 600)) {
            lastSeconds = seconds
            frames += 1
        }
    }

    /// Close the file. Returns nil if too few frames came in to be worth sending.
    func finish() async -> URL? {
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed, frames >= 8 else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}
