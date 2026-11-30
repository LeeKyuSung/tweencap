import CoreVideo
import Foundation

/// Finds repeated frames.
///
/// A console running a 30 fps game over a 60 Hz signal sends every picture twice. Each frame's luma is compared with
/// the last kept frame on a sample grid (96x54 by default).
///
/// In compressed video (stream recordings and the like) even repeated frames carry noise, so the mean difference alone
/// confuses them with slow motion. Real motion changes a lot where things move, so the 95th percentile of the per-point
/// difference (`p95`) is checked as well. From an uncompressed capture card the difference of a repeat is almost zero.
public struct DuplicateDetector {
    public struct Measure: Sendable {
        /// Mean per-point luma difference (0 to 255)
        public let mean: Double
        /// 95th percentile of the per-point luma difference
        public let p95: Double
    }

    /// A frame is a repeat when mean < meanThreshold and p95 < p95Threshold
    public var meanThreshold: Double
    public var p95Threshold: Double
    public let gridX: Int
    public let gridY: Int
    private var reference: [UInt8] = []

    public init(meanThreshold: Double = 1.5, p95Threshold: Double = 6, gridX: Int = 96, gridY: Int = 54) {
        self.meanThreshold = meanThreshold
        self.p95Threshold = p95Threshold
        self.gridX = gridX
        self.gridY = gridY
    }

    public mutating func reset() { reference = [] }

    /// Whether the frame repeats the reference, and the difference. A new frame becomes the reference.
    /// With `force`, the frame is taken as new even when the difference is small (timing already says it is new).
    public mutating func check(_ pb: CVPixelBuffer, force: Bool = false) -> (duplicate: Bool, measure: Measure) {
        let samples = Self.sample(pb, gridX: gridX, gridY: gridY)
        guard !reference.isEmpty, reference.count == samples.count, !samples.isEmpty else {
            reference = samples
            return (false, Measure(mean: .infinity, p95: .infinity))
        }
        var hist = [Int](repeating: 0, count: 256)
        var sum = 0
        samples.withUnsafeBufferPointer { s in
            reference.withUnsafeBufferPointer { r in
                for i in 0..<s.count {
                    let d = abs(Int(s[i]) - Int(r[i]))
                    sum += d
                    hist[d] += 1
                }
            }
        }
        let n = samples.count
        let target = Int(Double(n) * 0.95)
        var acc = 0
        var p95 = 255
        for v in 0..<256 {
            acc += hist[v]
            if acc >= target { p95 = v; break }
        }
        let m = Measure(mean: Double(sum) / Double(n), p95: Double(p95))
        if !force && m.mean < meanThreshold && m.p95 < p95Threshold { return (true, m) }
        reference = samples
        return (false, m)
    }

    static func sample(_ pb: CVPixelBuffer, gridX: Int, gridY: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        var out = [UInt8]()
        out.reserveCapacity(gridX * gridY)
        let tenBit: Set<OSType> = [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
        ]
        if CVPixelBufferIsPlanar(pb) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return [] }
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let p = base.assumingMemoryBound(to: UInt8.self)
            let wide = tenBit.contains(fmt)
            for gy in 0..<gridY {
                let y = (gy * 2 + 1) * h / (gridY * 2)
                for gx in 0..<gridX {
                    let x = (gx * 2 + 1) * w / (gridX * 2)
                    // 10-bit formats keep the value in the high bits of a 16-bit word: read the high byte only
                    out.append(wide ? p[y * bpr + x * 2 + 1] : p[y * bpr + x])
                }
            }
        } else {
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return [] }
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let p = base.assumingMemoryBound(to: UInt8.self)
            for gy in 0..<gridY {
                let y = (gy * 2 + 1) * h / (gridY * 2)
                for gx in 0..<gridX {
                    let x = (gx * 2 + 1) * w / (gridX * 2)
                    out.append(p[y * bpr + x * 4 + 1])  // G of BGRA
                }
            }
        }
        return out
    }
}
