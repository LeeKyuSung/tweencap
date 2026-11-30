import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum FGError: Error, CustomStringConvertible {
    case unsupported(String)
    case setup(String)
    case processing(String)
    /// An Objective-C exception was thrown inside Apple's interpolation engine (caught by FGObjC).
    /// That session must not be used again.
    case processorException(String)

    public var description: String {
        switch self {
        case .unsupported(let s): return "Not supported: \(s)"
        case .setup(let s): return "Setup failed: \(s)"
        case .processing(let s): return "Processing failed: \(s)"
        case .processorException(let s): return "Interpolation engine exception: \(s)"
        }
    }
}

/// Number of Mach port names in this process. The engine's Metal call path leaked one port per call;
/// this is logged so a leak shows up as a count that only ever grows.
public func machPortCount() -> Int {
    var names: mach_port_name_array_t?
    var nCount: mach_msg_type_number_t = 0
    var types: mach_port_type_array_t?
    var tCount: mach_msg_type_number_t = 0
    guard mach_port_names(mach_task_self_, &names, &nCount, &types, &tCount) == KERN_SUCCESS else { return -1 }
    if let names {
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: names)),
                      vm_size_t(Int(nCount) * MemoryLayout<mach_port_name_t>.stride))
    }
    if let types {
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: types)),
                      vm_size_t(Int(tCount) * MemoryLayout<mach_port_type_t>.stride))
    }
    return Int(nCount)
}

/// Turns an OSType pixel format into a four-character code such as '420v'.
public func fourCC(_ v: OSType) -> String {
    let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    if bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) {
        return String(bytes: bytes, encoding: .ascii) ?? "\(v)"
    }
    return "\(v)"
}

/// A pool that recycles IOSurface-backed pixel buffers of one size and format.
public final class PixelBufferPool {
    public let pool: CVPixelBufferPool
    public let width: Int
    public let height: Int
    public let pixelFormat: OSType
    public let attributes: [String: Any]

    public init(width: Int, height: Int, pixelFormat: OSType, requirements: [String: Any] = [:], minimumCount: Int = 6) throws {
        let mine: [String: Any] = [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var resolved: CFDictionary?
        let list = [requirements as CFDictionary, mine as CFDictionary] as CFArray
        let st = CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault, list, &resolved)
        guard st == kCVReturnSuccess, let resolved else { throw FGError.setup("merging pixel buffer attributes (\(st))") }
        // Pin size and format to our values (the requirements may list several formats).
        var attrs = (resolved as NSDictionary) as? [String: Any] ?? [:]
        attrs[kCVPixelBufferWidthKey as String] = width
        attrs[kCVPixelBufferHeightKey as String] = height
        attrs[kCVPixelBufferPixelFormatTypeKey as String] = pixelFormat
        attributes = attrs
        var p: CVPixelBufferPool?
        // Never age buffers out (MaximumBufferAge 0). With the default of one second, idle buffers were freed and
        // recreated as new IOSurfaces, and each time interpolation stalled for about 500 ms.
        let poolAttrs = [kCVPixelBufferPoolMinimumBufferCountKey as String: minimumCount,
                         kCVPixelBufferPoolMaximumBufferAgeKey as String: 0] as CFDictionary
        let st2 = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, attrs as CFDictionary, &p)
        guard st2 == kCVReturnSuccess, let p else { throw FGError.setup("creating pixel buffer pool (\(st2))") }
        pool = p
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
    }

    public func make() throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        guard st == kCVReturnSuccess, let pb else { throw FGError.processing("allocating pixel buffer (\(st))") }
        return pb
    }
}

/// Copies a pixel buffer into one of another format or size (in hardware).
public final class PixelTransfer {
    private let session: VTPixelTransferSession

    public init() throws {
        var s: VTPixelTransferSession?
        let st = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &s)
        guard st == noErr, let s else { throw FGError.setup("VTPixelTransferSession (\(st))") }
        session = s
    }

    public func copy(_ src: CVPixelBuffer, to dst: CVPixelBuffer) throws {
        let st = VTPixelTransferSessionTransferImage(session, from: src, to: dst)
        guard st == noErr else { throw FGError.processing("pixel transfer (\(st))") }
        CVBufferPropagateAttachments(src, dst)
    }
}

/// A set of timings (added in seconds, reported in milliseconds).
public struct Stats {
    public private(set) var values: [Double] = []
    public init() {}
    public mutating func add(_ seconds: Double) { values.append(seconds) }
    public var count: Int { values.count }
    public var mean: Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
    public var max: Double { values.max() ?? 0 }
    public func percentile(_ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let i = Swift.min(s.count - 1, Swift.max(0, Int((p / 100.0) * Double(s.count - 1) + 0.5)))
        return s[i]
    }
    public func dropping(first n: Int) -> Stats {
        var s = Stats()
        for v in values.dropFirst(n) { s.add(v) }
        return s
    }
    public var summaryMS: String {
        String(format: "mean %.2f ms · median %.2f · p95 %.2f · max %.2f (%d runs)",
               mean * 1000, percentile(50) * 1000, percentile(95) * 1000, max * 1000, count)
    }
    public var json: [String: Any] {
        ["count": count, "mean_ms": mean * 1000, "p50_ms": percentile(50) * 1000,
         "p95_ms": percentile(95) * 1000, "p99_ms": percentile(99) * 1000, "max_ms": max * 1000]
    }
}
