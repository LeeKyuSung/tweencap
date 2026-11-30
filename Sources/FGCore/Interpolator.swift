import CoreMedia
import CoreVideo
import FGObjC
import Foundation
import Metal
import VideoToolbox

/// How VTFrameProcessor is called.
public enum ProcessAPI: String, CaseIterable, Sendable {
    /// process(parameters:completionHandler:)
    case completion
    /// processWithParameters:frameOutputHandler: (the call behind Swift's process(parameters:) stream), wrapped by FGObjC.
    /// The default. Reports every output frame, and an Objective-C exception inside does not crash the app.
    case stream
    /// process(with: MTLCommandBuffer, parameters:) — encode into a Metal command buffer and wait for it.
    /// Not used: every call leaks one Mach port that is not released even when the session ends. At about 65,000 ports
    /// the engine throws (-[__NSArrayM insertObject:atIndex:] with nil) and the app dies, which at 30 interpolations per
    /// second is roughly 36 minutes (seen on macOS 27.2.1, M1 Pro and M4). The other two call paths do not leak.
    case metal
}

/// Interpolation mode.
public enum FGMode: String, CaseIterable, Sendable {
    /// Low-latency interpolation, one in-between frame at the same size (30 → 60 fps). macOS 26
    case fi
    /// Low-latency interpolation plus 2x upscaling (e.g. 960x540 30 fps → 1920x1080 60 fps). macOS 26
    case fisr
    /// High-quality frame rate conversion, normal (speed first). macOS 15.4
    case frc
    /// High-quality frame rate conversion, quality first. macOS 15.4
    case frcq

    public var scale: Int { self == .fisr ? 2 : 1 }

    public var label: String {
        switch self {
        case .fi: return "low-latency interpolation"
        case .fisr: return "low-latency interpolation + 2x upscale"
        case .frc: return "frame rate conversion (normal)"
        case .frcq: return "frame rate conversion (quality)"
        }
    }

    public var isSupported: Bool {
        switch self {
        case .fi, .fisr: return VTLowLatencyFrameInterpolationConfiguration.isSupported
        case .frc, .frcq: return VTFrameRateConversionConfiguration.isSupported
        }
    }
}

/// Wraps Apple's VideoToolbox frame interpolation (VTFrameProcessor).
///
/// Given the previous and the current frame it makes the frame halfway between them (phase 0.5). In `fisr` mode it
/// returns both the middle frame and the current frame at twice the size (the previous frame is not upscaled — see the
/// header documentation).
///
/// Size limit: macOS 26 has no API to ask for the limit. On an M1 Pro low-latency interpolation was limited to 720p.
/// Above the limit the session starts but processing fails with -19730 ("Processor is not initialized"), so sizes are
/// tried for real (`verify`, `probe`) before one is chosen.
public final class Interpolator {
    public let mode: FGMode
    public let width: Int
    public let height: Int
    public let outputWidth: Int
    public let outputHeight: Int
    public let pixelFormat: OSType
    public let configuration: any VTFrameProcessorConfiguration
    /// Seconds it took to start the session (load the model)
    public let sessionStartSeconds: Double

    /// Call path (switchable to compare speed and stalls). The Metal path leaks ports and is not used (ProcessAPI.metal)
    public var api: ProcessAPI = .stream
    /// Number of interpolation calls on this session (including `verify`)
    public private(set) var processCount = 0

    /// For testing: with FG_TEST_EXCEPTION_EVERY=N, every Nth call throws as if the engine raised an exception
    /// (to exercise recovery).
    static let testExceptionEvery: Int? = ProcessInfo.processInfo.environment["FG_TEST_EXCEPTION_EVERY"]
        .flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil }

    /// Abandons an engine that threw an exception. Such an engine is left with an internal lock (os_unfair_lock) held,
    /// so calling, ending or releasing it crashes or hangs (calling it again crashed with "lock already owned").
    /// It is therefore never ended and is kept alive until the process exits (wasting one engine's memory; the pipeline
    /// stops interpolating after more than three of these in a minute).
    public func abandon() {
        ended = true
        Self.graveyardLock.withLock { Self.graveyard.append(self) }
    }
    private static let graveyardLock = NSLock()
    nonisolated(unsafe) private static var graveyard: [Interpolator] = []

    private let processor = VTFrameProcessor()
    private let sourcePool: PixelBufferPool
    private let destinationPool: PixelBufferPool
    private let transfer: PixelTransfer
    private var ended = false
    private lazy var metalQueue: MTLCommandQueue? = MTLCreateSystemDefaultDevice()?.makeCommandQueue()

    public static func makeConfiguration(width: Int, height: Int, mode: FGMode) -> (any VTFrameProcessorConfiguration)? {
        switch mode {
        case .fi:
            return VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1)
        case .fisr:
            return VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, spatialScaleFactor: 2)
        case .frc:
            return VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                                                      qualityPrioritization: .normal, revision: .revision1)
        case .frcq:
            return VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                                                      qualityPrioritization: .quality, revision: .revision1)
        }
    }

    public static func supportedPixelFormats(_ cfg: any VTFrameProcessorConfiguration) -> [OSType] {
        if let c = cfg as? VTLowLatencyFrameInterpolationConfiguration { return c.supportedPixelFormats }
        if let c = cfg as? VTFrameRateConversionConfiguration { return c.supportedPixelFormats }
        return []
    }

    public init(width: Int, height: Int, mode: FGMode,
                preferredPixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) throws {
        guard mode.isSupported else { throw FGError.unsupported("this Mac does not support \(mode.label)") }
        guard let cfg = Self.makeConfiguration(width: width, height: height, mode: mode) else {
            throw FGError.unsupported("cannot configure \(mode.label) at \(width)x\(height)")
        }
        configuration = cfg
        self.mode = mode
        self.width = width
        self.height = height
        outputWidth = width * mode.scale
        outputHeight = height * mode.scale
        let formats = Self.supportedPixelFormats(cfg)
        guard let first = formats.first else { throw FGError.unsupported("no supported pixel format") }
        pixelFormat = formats.contains(preferredPixelFormat) ? preferredPixelFormat : first
        sourcePool = try PixelBufferPool(width: width, height: height, pixelFormat: pixelFormat,
                                         requirements: cfg.sourcePixelBufferAttributes)
        destinationPool = try PixelBufferPool(width: outputWidth, height: outputHeight, pixelFormat: pixelFormat,
                                              requirements: cfg.destinationPixelBufferAttributes, minimumCount: 8)
        transfer = try PixelTransfer()
        let t0 = CFAbsoluteTimeGetCurrent()
        try processor.startSession(configuration: cfg)
        sessionStartSeconds = CFAbsoluteTimeGetCurrent() - t0
    }

    deinit { end() }

    public func end() {
        guard !ended else { return }
        ended = true
        processor.endSession()
    }

    /// Returns a buffer the engine accepts (IOSurface, same size and format): the buffer itself if it already fits,
    /// otherwise a copied and scaled one.
    public func prepareSource(_ pb: CVPixelBuffer) throws -> CVPixelBuffer {
        if CVPixelBufferGetIOSurface(pb) != nil,
           CVPixelBufferGetPixelFormatType(pb) == pixelFormat,
           CVPixelBufferGetWidth(pb) == width,
           CVPixelBufferGetHeight(pb) == height {
            return pb
        }
        let out = try sourcePool.make()
        try transfer.copy(pb, to: out)
        return out
    }

    public struct Result {
        /// The middle (phase 0.5) frame
        public let interpolated: CVPixelBuffer
        public let interpolatedPTS: CMTime
        /// In fisr mode, the current frame upscaled 2x
        public let upscaledSource: CVPixelBuffer?
        /// Seconds from the call until the engine finished
        public let seconds: Double
    }

    public func interpolate(previous: CVPixelBuffer, previousPTS: CMTime,
                            current: CVPixelBuffer, currentPTS: CMTime) async throws -> Result {
        guard let prevF = VTFrameProcessorFrame(buffer: previous, presentationTimeStamp: previousPTS),
              let curF = VTFrameProcessorFrame(buffer: current, presentationTimeStamp: currentPTS) else {
            throw FGError.processing("cannot wrap input frames (buffer not IOSurface-backed?)")
        }
        let half = CMTimeMultiplyByRatio(CMTimeSubtract(currentPTS, previousPTS), multiplier: 1, divisor: 2)
        let midPTS = CMTimeAdd(previousPTS, half)
        let midBuf = try destinationPool.make()
        guard let midF = VTFrameProcessorFrame(buffer: midBuf, presentationTimeStamp: midPTS) else {
            throw FGError.processing("cannot wrap output frame")
        }
        var upBuf: CVPixelBuffer?
        let params: (any VTFrameProcessorParameters)?
        switch mode {
        case .fi:
            params = VTLowLatencyFrameInterpolationParameters(sourceFrame: curF, previousFrame: prevF,
                                                              interpolationPhase: [0.5], destinationFrames: [midF])
        case .fisr:
            let b = try destinationPool.make()
            guard let f = VTFrameProcessorFrame(buffer: b, presentationTimeStamp: currentPTS) else {
                throw FGError.processing("cannot wrap upscaled output frame")
            }
            upBuf = b
            params = VTLowLatencyFrameInterpolationParameters(sourceFrame: curF, previousFrame: prevF,
                                                              interpolationPhase: [0.5], destinationFrames: [midF, f])
        case .frc, .frcq:
            params = VTFrameRateConversionParameters(sourceFrame: prevF, nextFrame: curF, opticalFlow: nil,
                                                     interpolationPhase: [0.5], submissionMode: .sequential,
                                                     destinationFrames: [midF])
        }
        guard let params else { throw FGError.processing("cannot create interpolation parameters") }
        let t0 = CFAbsoluteTimeGetCurrent()
        processCount += 1
        if let every = Self.testExceptionEvery, processCount % every == 0 {
            throw FGError.processorException("call \(processCount): test (FG_TEST_EXCEPTION_EVERY)")
        }
        switch api {
        case .completion:
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                processor.process(parameters: params) { _, error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
        case .stream:
            // Call the function behind Swift's process(parameters:) stream directly through FGObjC: it does not leak
            // ports, and an Objective-C exception inside comes back as processorException instead of crashing the app.
            let n = processCount
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let once = ResumeOnce(c)
                if let reason = FGProcessWithParameters(processor, params, { error in once.resume(error) }) {
                    once.resume(FGError.processorException("call \(n): \(reason)"))
                }
            }
        case .metal:
            guard let queue = metalQueue, let cb = queue.makeCommandBuffer() else {
                throw FGError.processing("cannot create Metal command buffer")
            }
            // Wrapped so an Objective-C exception inside does not crash the app (FGObjC)
            if let reason = FGProcessWithCommandBuffer(processor, cb, params) {
                throw FGError.processorException("call \(processCount): \(reason)")
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                cb.addCompletedHandler { _ in c.resume() }
                cb.commit()
            }
            if let error = cb.error { throw error }
        }
        let dt = CFAbsoluteTimeGetCurrent() - t0
        CVBufferPropagateAttachments(current, midBuf)
        if let upBuf { CVBufferPropagateAttachments(current, upBuf) }
        return Result(interpolated: midBuf, interpolatedPTS: midPTS, upscaledSource: upBuf, seconds: dt)
    }
}

/// Resumes a continuation exactly once. Safe when the engine reports both an error and the final frame, or reports
/// late after an exception.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ c: CheckedContinuation<Void, Error>) { continuation = c }

    func resume(_ error: Error?) {
        let c: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        guard let c else { return }
        if let error { c.resume(throwing: error) } else { c.resume() }
    }
}

extension Interpolator {
    public struct ProbeResult: Sendable {
        public let width: Int
        public let height: Int
        public let mode: FGMode
        public let ok: Bool
        public let sessionStartMS: Double
        public let meanMS: Double
        public let p95MS: Double
        public let error: String?
    }

    /// Runs one interpolation to check that this size and mode really work.
    ///
    /// Uses the completion-handler call: above the size limit it fails with -19730, whereas the Metal call finishes
    /// without an error and leaves the output empty (green), as seen on an M1 Pro at 1080p. The result is also checked
    /// for being empty.
    public func verify(sample: CVPixelBuffer) async throws {
        let saved = api
        api = .completion
        defer { api = saved }
        let a = try prepareSource(sample)
        let r = try await interpolate(previous: a, previousPTS: .zero, current: a, currentPTS: CMTime(value: 1, timescale: 30))
        if Self.isBlank(r.interpolated) {
            throw FGError.unsupported("\(width)x\(height): interpolation produced an empty frame")
        }
    }

    /// Times interpolation on this session with the call path used at run time (`api`).
    ///
    /// Runs `warmup` calls that are not counted, then up to `runs` timed calls, and returns the median in seconds.
    /// Stops early once two timed calls in a row exceed `abortAbove` seconds (the size is clearly too slow, and each
    /// extra call delays the start of the picture).
    public func timeInterpolation(sample: CVPixelBuffer, warmup: Int = 2, runs: Int = 6,
                                  abortAbove: Double? = nil) async throws -> Double {
        let a = try prepareSource(sample)
        var times: [Double] = []
        var slowInARow = 0
        var pts: Int64 = 0
        for i in 0..<(warmup + runs) {
            let r = try await interpolate(previous: a, previousPTS: CMTime(value: pts, timescale: 60),
                                          current: a, currentPTS: CMTime(value: pts + 2, timescale: 60))
            pts += 2
            guard i >= warmup else { continue }
            times.append(r.seconds)
            if let limit = abortAbove {
                slowInARow = r.seconds > limit ? slowInARow + 1 : 0
                if slowInARow >= 2 { break }
            }
        }
        let sorted = times.sorted()
        return sorted.isEmpty ? .infinity : sorted[sorted.count / 2]
    }

    /// True when the luma plane is all zero (nothing was drawn).
    public static func isBlank(_ pb: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return true }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0)
        let h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = base.assumingMemoryBound(to: UInt8.self)
        for gy in 0..<32 {
            let y = (gy * 2 + 1) * h / 64
            for gx in 0..<32 where p[y * bpr + (gx * 2 + 1) * w / 64] != 0 {
                return false
            }
        }
        return true
    }

    /// Runs `runs` real interpolations on two frames to see whether this size and mode work, and how fast.
    public static func probe(width: Int, height: Int, mode: FGMode, a: CVPixelBuffer, b: CVPixelBuffer,
                             runs: Int = 12) async -> ProbeResult {
        do {
            let interp = try Interpolator(width: width, height: height, mode: mode)
            defer { interp.end() }
            try await interp.verify(sample: a)
            let pa = try interp.prepareSource(a)
            let pb = try interp.prepareSource(b)
            var st = Stats()
            for i in 0..<runs {
                let r = try await interp.interpolate(previous: pa, previousPTS: CMTime(value: Int64(2 * i), timescale: 60),
                                                     current: pb, currentPTS: CMTime(value: Int64(2 * i + 2), timescale: 60))
                st.add(r.seconds)
            }
            let warm = st.count > 3 ? st.dropping(first: 2) : st
            return ProbeResult(width: width, height: height, mode: mode, ok: true,
                               sessionStartMS: interp.sessionStartSeconds * 1000,
                               meanMS: warm.mean * 1000, p95MS: warm.percentile(95) * 1000, error: nil)
        } catch {
            let ns = error as NSError
            let text = ns.domain == VTFrameProcessorErrorDomain ? "\(ns.code) \(ns.localizedDescription)" : "\(error)"
            return ProbeResult(width: width, height: height, mode: mode, ok: false, sessionStartMS: 0,
                               meanMS: 0, p95MS: 0, error: text)
        }
    }
}
