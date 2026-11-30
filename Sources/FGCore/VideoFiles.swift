import AVFoundation
import CoreImage
import CoreVideo
import Foundation

/// Reads a video file one frame at a time into IOSurface-backed pixel buffers.
public final class VideoFileReader {
    public let width: Int
    public let height: Int
    public let nominalFrameRate: Float
    public let duration: Double
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput

    public init(url: URL, start: Double = 0, length: Double? = nil,
                pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw FGError.setup("no video track: \(url.lastPathComponent)")
        }
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        let total = try await asset.load(.duration)
        width = Int(size.width)
        height = Int(size.height)
        nominalFrameRate = fps
        duration = total.seconds
        reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        let startT = CMTime(seconds: start, preferredTimescale: 60000)
        let endSeconds = Swift.min(total.seconds, start + (length ?? total.seconds))
        let endT = CMTime(seconds: endSeconds, preferredTimescale: 60000)
        reader.timeRange = CMTimeRange(start: startT, end: endT)
        guard reader.startReading() else {
            throw FGError.setup("could not start reading: \(reader.error?.localizedDescription ?? "?")")
        }
    }

    /// The next frame (pixel buffer, presentation time), or nil at the end.
    public func next() -> (CVPixelBuffer, CMTime)? {
        while let sb = output.copyNextSampleBuffer() {
            if let pb = CMSampleBufferGetImageBuffer(sb) {
                return (pb, CMSampleBufferGetPresentationTimeStamp(sb))
            }
        }
        return nil
    }

    public func cancel() { reader.cancelReading() }
}

/// Writes pixel buffers to an HEVC movie file (BT.709 SDR).
public final class VideoFileWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var started = false
    private var lastPTS = CMTime.negativeInfinity
    public private(set) var framesWritten = 0

    public init(url: URL, width: Int, height: Int, bitrate: Int, frameRate: Int = 60) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else {
            throw FGError.setup("could not start writing: \(writer.error?.localizedDescription ?? "?")")
        }
    }

    public func append(_ pb: CVPixelBuffer, pts: CMTime) throws {
        if !started {
            writer.startSession(atSourceTime: pts)
            started = true
        }
        guard CMTimeCompare(pts, lastPTS) > 0 else { return }
        while !input.isReadyForMoreMediaData { usleep(500) }
        guard adaptor.append(pb, withPresentationTime: pts) else {
            throw FGError.processing("writing frame: \(writer.error?.localizedDescription ?? "?")")
        }
        lastPTS = pts
        framesWritten += 1
    }

    public func finish() async throws {
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw FGError.processing("finishing file: \(writer.error?.localizedDescription ?? "?")")
        }
    }
}

/// Saves a pixel buffer as JPEG (for visual checks).
///
/// Renders on the CPU: rendering on the GPU timed out (kIOGPUCommandBufferCallbackErrorTimeout) while interpolation
/// was using the GPU.
public enum ImageDump {
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let context = CIContext(options: [.workingColorSpace: srgb, .useSoftwareRenderer: true])

    public static func writeJPEG(_ pb: CVPixelBuffer, to url: URL, quality: Double = 0.92) throws {
        let image = CIImage(cvPixelBuffer: pb)
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        try context.writeJPEGRepresentation(of: image, to: url, colorSpace: srgb, options: [key: quality])
    }
}
