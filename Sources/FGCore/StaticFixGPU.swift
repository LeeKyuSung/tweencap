import CoreVideo
import Foundation
import Metal

/// GPU part of the per-pixel in-between frame repair (MidFixer `Method.pixel`). MidFixer first judges the frame pair on
/// the CPU (scene cut, whole-picture pan, subtitle change, moving markers and text rows) and then calls this.
///
/// Three weights are chosen per pixel, and the in-between frame (M) is repaired in place.
/// - Static wS: pixels that are nearly the same in both real frames (P, C; small threshold) and have texture (letter
///   strokes, outlines) → (P+C)/2. To reject a single pixel that matches by chance, the 3x3 difference sum must be
///   below what a 0.3-pixel motion would give on that texture (bright text pixels are accepted separately), and several
///   such pixels must lie within 9x9. The area grows by one pixel around them, but those pixels must also be nearly the
///   same in both frames. Flat areas are left alone (no blotches on sky or walls).
/// - Pan wT: when the CPU found that most of the picture moves as one piece (panning a full-screen map), the average of
///   P moved halfway and C moved back halfway, where the two agree at that pixel. Where they disagree (translucent
///   boxes, newly revealed edges), the interpolated value stays.
/// - Change wSw: in an in-between frame where a subtitle appears, disappears or changes, only letter-shaped pixels and
///   3 pixels around them inside the box chosen by the CPU come from the previous (or next) real frame.
/// - Moving markers (kMark): cyan markers that follow objects on screen (vehicle and destination markers, dashed
///   interaction circles) were erased or drawn twice by the interpolation. When the CPU has paired the cyan blobs of the
///   two frames and measured the shift, the marker shape of P (cyan plus white text with a dark outline, 1 to 2 pixels
///   around) is drawn moved by half the shift (averaged with C moved back halfway where they agree). Erasing cyan ghosts
///   left in M at the P and C marker positions with the other real frame (mkGhost) exists but is off by default
///   (on fast scenes the background patches stood out more than the ghost).
/// - Moving text rows (kTextMv): rows of text attached to objects that move across the screen (interaction prompts).
///   When the CPU has paired the text rows of the two frames and measured the shift, pixels around the row (at its P
///   and C positions) that the shift explains get no static or subtitle-change repair (kFlags), and at the halfway
///   position pixels where P moved halfway and C moved back halfway agree are drawn as their average (the background
///   where they disagree stays interpolated).
/// - Moving repeated patterns: static candidates whose in-between pixel is explained by another motion (across the
///   pattern's grain) are left out of the static pixels (railing bars or double road lines moving by one pattern period
///   matched in both real frames by chance; kRep turns kFlags bit 1 into 64).
/// - Top and bottom edge rows (kEdge): the edge rows Apple's low-latency interpolation spoils at 1080 rows (it reads
///   outside the top and bottom of the picture as 0) are filled from the real frames, moved by the edge band motion
///   MidFixer measured (a green line at the bottom).
public final class StaticFixGPU {
    /// Same layout as the shader (4 bytes per Int32 and Float)
    public struct Params: Sendable {
        public var w: Int32 = 0, h: Int32 = 0
        public var kind: Int32 = 0  // 0 = 420v/420f, 1 = RGhA
        public var tS: Int32 = 10, tSC: Int32 = 8, tLoose: Int32 = 16
        public var alpha: Float = 0.3, nz: Float = 3
        public var structMin: Int32 = 32, densMin: Int32 = 8
        public var textY: Int32 = 170, textChroma: Int32 = 20
        public var useT: Int32 = 0
        public var ax: Int32 = 0, ay: Int32 = 0, bx: Int32 = 0, by: Int32 = 0
        public var e0: Float = 6, e1: Float = 12
        public var useSw: Int32 = 0, swSrc: Int32 = 0, swMaskP: Int32 = 0, swMaskC: Int32 = 0
        public var bx0: Int32 = 0, by0: Int32 = 0, bx1: Int32 = 0, by1: Int32 = 0
        public var swY: Int32 = 140, swOutY: Int32 = 100, swR: Int32 = 4
        public var countMin: Int32 = 12
        /// Whether the real frame before P (PP) was passed during a pan (a static pixel must then match in PP, P and C)
        public var usePP: Int32 = 0
        /// Moving markers (kMark): on, number of markers, cyan pixel (luma at least tealY, Cr at most tealCr, Cb at least
        /// tealCb), white text luma, match thresholds between the two frames
        public var useMk: Int32 = 0, mkCount: Int32 = 0
        public var tealY: Int32 = 110, tealCr: Int32 = 108, tealCb: Int32 = 116
        public var mkWhiteY: Int32 = 170
        /// Erase cyan ghosts left in the in-between frame with the real frame's background (1 = on). Off by default: when
        /// the camera turns fast, background from another moment shows as patches, which stood out more than a faint
        /// ghost
        public var mkGhost: Int32 = 0
        public var mkE0: Float = 10, mkE1: Float = 28
        /// Moving text rows: on, number of rows, drawing thresholds (fully drawn when the mean 3x3 luma difference of
        /// the two moved frames is at most txE0, not drawn above txE1), threshold for turning off the static repair (is
        /// the pixel explained by the shift: luma difference between the C pixel and the P pixel before the shift, or
        /// between the P pixel and the C pixel after the shift)
        public var useTx: Int32 = 0, txCount: Int32 = 0
        public var txE0: Float = 8, txE1: Float = 20
        public var txExplain: Int32 = 16
        /// Letter body luma and outline luma (MidFixer passes txY and txOutY)
        public var txY: Int32 = 180, txOutY: Int32 = 110
        /// Moving repeated patterns: a, for which the in-between frame matches both P moved by a and C moved back by a,
        /// is searched across the pattern's grain from consMin to consR pixels in half-pixel steps (shift 2a between the
        /// real frames). consR 0 turns the search off
        public var consR: Int32 = 24, consMin: Int32 = 2
        /// Top and bottom edge rows (kEdge): on (run sets it), horizontal segment width and count (one EdgeSeg per segment)
        public var useEdge: Int32 = 0, edgeSegW: Int32 = 128, edgeSegN: Int32 = 0
        /// Size of the list of pixels to search for moving repeated patterns (run sets it)
        public var repCap: Int32 = 0
        public init() {}
    }

    /// One moving marker: the box around the marker in P (x0..x1, y0..y1, including a margin), the shift from P to C
    /// (dx, dy), and the shift to the halfway position (ax, ay; the rest is on the C side).
    /// Moving text rows use the same shape. g = C luma / P luma (text fading in or out; 1 for markers)
    public struct Marker: Sendable {
        public var x0: Int32, y0: Int32, x1: Int32, y1: Int32
        public var dx: Int32, dy: Int32, ax: Int32, ay: Int32
        public var g: Float = 1
        /// Text rows: left edge of the box that holds text pixels (at the P position). Left of it (the extension for
        /// button icons), pixels are drawn only where the two moved frames match in 3x3
        public var ix0: Int32 = 0
        public init(x0: Int, y0: Int, x1: Int, y1: Int, dx: Int, dy: Int, ax: Int, ay: Int, g: Float = 1, ix0: Int = 0) {
            self.x0 = Int32(x0); self.y0 = Int32(y0); self.x1 = Int32(x1); self.y1 = Int32(y1)
            self.dx = Int32(dx); self.dy = Int32(dy); self.ax = Int32(ax); self.ay = Int32(ay)
            self.g = g
            self.ix0 = Int32(ix0)
        }
    }
    /// Motion of one segment of the top or bottom edge band (P → C, full-size pixels). MidFixer measures it
    public struct EdgeSeg: Sendable {
        public var dx: Int32, dy: Int32
        public init(dx: Int, dy: Int) { self.dx = Int32(dx); self.dy = Int32(dy) }
    }
    /// The most rows the edge fill handles (top band |dy|/2, bottom band |dy|/2 + 2; MidFixer.edgeRange 48 plus 10 pixels
    /// of refinement gives up to 58 pixels)
    public static let edgeMaxRows = 32
    public static let maxMarkers = 16
    public static let maxTexts = 8

    /// Changed pixels (luma changed by more than countMin): the static, pan and change shares and the total
    public struct Counts {
        /// Luma pixels changed by the top and bottom edge row fill
        public var edge = 0
        public var stat = 0, trans = 0, sw = 0, total = 0, big = 0
        /// Pixels whose luma moving-marker repair changed by more than countMin (drawing and ghost erasing)
        public var mark = 0
        /// Pixels whose luma moving-text drawing changed by more than countMin
        public var text = 0
        /// Moving repeated patterns: static candidates whose in-between frame motion was searched, and those of them left
        /// out as a moving pattern
        public var repTried = 0, repMoving = 0
        /// Time the GPU actually spent (command buffer start to end, without waiting)
        public var kernelMS = 0.0
    }

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let flagsPS: MTLComputePipelineState
    private let blendPS: MTLComputePipelineState
    private let markPS: MTLComputePipelineState
    private let textPS: MTLComputePipelineState
    private let edgePS: MTLComputePipelineState
    private let repArgsPS: MTLComputePipelineState
    private let repPS: MTLComputePipelineState
    /// Moving repeated patterns: the list of pixels to search that kFlags gathers (x | y << 16), and the threadgroup
    /// count to run for it (indirect dispatch arguments)
    private var repList: MTLBuffer?
    private let repArgs: MTLBuffer
    private var cache: CVMetalTextureCache?
    private var flags: MTLTexture?
    private let counters: MTLBuffer

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              device.readWriteTextureSupport == .tier2 else { return nil }
        self.device = device
        self.queue = queue
        do {
            let lib = try device.makeLibrary(source: Self.source, options: nil)
            func make(_ n: String) throws -> MTLComputePipelineState {
                guard let f = lib.makeFunction(name: n) else { throw FGError.setup("missing shader function: \(n)") }
                return try device.makeComputePipelineState(function: f)
            }
            flagsPS = try make("kFlags")
            blendPS = try make("kBlend")
            markPS = try make("kMark")
            textPS = try make("kTextMv")
            edgePS = try make("kEdge")
            repArgsPS = try make("kRepArgs")
            repPS = try make("kRep")
        } catch {
            NSLog("StaticFixGPU shader error: \(error)")
            return nil
        }
        guard let b = device.makeBuffer(length: 64, options: .storageModeShared),
              let a = device.makeBuffer(length: 16, options: .storageModePrivate) else { return nil }
        counters = b
        repArgs = a
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard cache != nil else { return nil }
    }

    private func texture(_ pb: CVPixelBuffer, plane: Int, format: MTLPixelFormat, write: Bool, keep: inout [CVMetalTexture]) -> MTLTexture? {
        guard let cache else { return nil }
        let planar = CVPixelBufferGetPlaneCount(pb) > 0
        let w = planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb)
        let h = planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb)
        let usage: MTLTextureUsage = write ? [.shaderRead, .shaderWrite] : [.shaderRead]
        let attrs = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        var out: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, attrs, format, w, h, plane, &out) == kCVReturnSuccess,
              let out, let t = CVMetalTextureGetTexture(out) else { return nil }
        keep.append(out)
        return t
    }

    private func scratch(_ w: Int, _ h: Int) -> Bool {
        if let f = flags, f.width == w, f.height == h, repList != nil { return true }
        let fd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: w, height: h, mipmapped: false)
        fd.usage = [.shaderRead, .shaderWrite]
        fd.storageMode = .private
        flags = device.makeTexture(descriptor: fd)
        // At most 1/8 of the picture is searched (pixels beyond that are not searched and stay static, as without the
        // search; 1080p tests had at most tens of thousands)
        repList = device.makeBuffer(length: max(4, w * h / 8) * 4, options: .storageModePrivate)
        return flags != nil && repList != nil
    }

    /// Repairs M in place. Returns nil on failure (M is then unchanged)
    public func run(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer, params: Params,
                    beforePrevious pp: CVPixelBuffer? = nil, markers: [Marker] = [], texts: [Marker] = [],
                    edges: [EdgeSeg] = []) -> Counts? {
        var prm = params
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m)
        prm.w = Int32(w)
        prm.h = Int32(h)
        guard scratch(w, h), let flags, let repList else { return nil }
        prm.repCap = Int32(repList.length / 4)
        var keep: [CVMetalTexture] = []
        let yuv = prm.kind == 0
        let yf: MTLPixelFormat = yuv ? .r8Unorm : .rgba16Float
        guard let pY = texture(p, plane: 0, format: yf, write: false, keep: &keep),
              let cY = texture(c, plane: 0, format: yf, write: false, keep: &keep),
              let mY = texture(m, plane: 0, format: yf, write: true, keep: &keep) else { return nil }
        var ppY = pY
        prm.usePP = 0
        if prm.useT != 0, let pp, CVPixelBufferGetWidth(pp) == w, CVPixelBufferGetHeight(pp) == h,
           CVPixelBufferGetPixelFormatType(pp) == CVPixelBufferGetPixelFormatType(m),
           let t = texture(pp, plane: 0, format: yf, write: false, keep: &keep) {
            ppY = t
            prm.usePP = 1
        }
        // RGhA has no separate chroma plane (the same texture fills the slot; the shader does not read it)
        var pC = pY, cC = cY, mC = mY
        if yuv {
            guard let a = texture(p, plane: 1, format: .rg8Unorm, write: false, keep: &keep),
                  let b = texture(c, plane: 1, format: .rg8Unorm, write: false, keep: &keep),
                  let d = texture(m, plane: 1, format: .rg8Unorm, write: true, keep: &keep) else { return nil }
            pC = a; cC = b; mC = d
        }
        var mks = Array(markers.prefix(Self.maxMarkers))
        if !yuv { mks.removeAll() }  // markers are judged for 420v only (the CPU reads the chroma plane)
        prm.useMk = mks.isEmpty ? 0 : 1
        prm.mkCount = Int32(mks.count)
        if mks.isEmpty { mks.append(Marker(x0: 0, y0: 0, x1: 0, y1: 0, dx: 0, dy: 0, ax: 0, ay: 0)) }
        var txs = Array(texts.prefix(Self.maxTexts))
        if !yuv { txs.removeAll() }  // text rows too are judged for 420v only
        prm.useTx = txs.isEmpty ? 0 : 1
        prm.txCount = Int32(txs.count)
        if txs.isEmpty { txs.append(Marker(x0: 0, y0: 0, x1: 0, y1: 0, dx: 0, dy: 0, ax: 0, ay: 0)) }
        // Top and bottom edge rows: top band segments, then bottom band segments. 420v only (the chroma plane is filled
        // too)
        var egs = yuv && !edges.isEmpty && edges.count % 2 == 0 ? edges : []
        prm.useEdge = egs.isEmpty ? 0 : 1
        prm.edgeSegN = Int32(egs.count / 2)
        if egs.isEmpty { egs.append(EdgeSeg(dx: 0, dy: 0)) }
        memset(counters.contents(), 0, 64)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1)
        if prm.useEdge != 0 {
            // First: fill the top and bottom edge rows the interpolation spoiled (reading outside the picture as 0) from
            // the real frames (the checks and repairs after this see the filled M)
            enc.setComputePipelineState(edgePS)
            enc.setTextures([pY, pC, cY, cC, mY, mC], range: 0..<6)
            enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(counters, offset: 0, index: 1)
            enc.setBytes(&egs, length: MemoryLayout<EdgeSeg>.stride * egs.count, index: 7)
            enc.dispatchThreadgroups(MTLSize(width: (w + 15) / 16, height: (Self.edgeMaxRows + 15) / 16, depth: 2), threadsPerThreadgroup: tg)
        }
        enc.setComputePipelineState(flagsPS)
        enc.setTextures([pY, pC, cY, cC, flags, ppY, mY, mC], range: 0..<8)
        enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(counters, offset: 0, index: 1)
        enc.setBytes(&mks, length: MemoryLayout<Marker>.stride * mks.count, index: 2)
        enc.setBytes(&txs, length: MemoryLayout<Marker>.stride * txs.count, index: 4)
        enc.setBuffer(repList, offset: 0, index: 5)
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        if prm.consR > 0 {
            // One thread per pixel kFlags put in the list (the GPU sets the threadgroup count from the list length). With
            // the search inside kFlags, kFlags got heavier even in frames that did not need it (M1 Pro: shader 3.7 →
            // 6.9 ms even with the search turned off)
            enc.setComputePipelineState(repArgsPS)
            enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(counters, offset: 0, index: 1)
            enc.setBuffer(repArgs, offset: 0, index: 6)
            enc.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1))
            enc.setComputePipelineState(repPS)
            enc.setTextures([pY, cY, mY, flags], range: 0..<4)
            enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(counters, offset: 0, index: 1)
            enc.setBuffer(repList, offset: 0, index: 5)
            enc.dispatchThreadgroups(indirectBuffer: repArgs, indirectBufferOffset: 0,
                                     threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        }
        enc.setComputePipelineState(blendPS)
        enc.setTextures([pY, pC, cY, cC, mY, mC, flags], range: 0..<7)
        enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(counters, offset: 0, index: 1)
        enc.dispatchThreadgroups(grid, threadsPerThreadgroup: tg)
        if prm.useTx != 0 {
            // One grid per row, as large as its halfway box, z = row index (after the static and change repair, before
            // the markers are drawn)
            var tw = 0, th = 0
            for t in txs {
                tw = max(tw, Int(t.x1 - t.x0))
                th = max(th, Int(t.y1 - t.y0))
            }
            enc.setComputePipelineState(textPS)
            enc.setTextures([pY, pC, cY, cC, mY, mC], range: 0..<6)
            enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(counters, offset: 0, index: 1)
            enc.setBytes(&txs, length: MemoryLayout<Marker>.stride * txs.count, index: 4)
            enc.dispatchThreadgroups(MTLSize(width: (tw + 15) / 16, height: (th + 15) / 16, depth: txs.count), threadsPerThreadgroup: tg)
        }
        if prm.useMk != 0 {
            // One grid per marker, as large as (P box ∪ C box), z = marker index
            var mw = 0, mh = 0
            for m in mks {
                mw = max(mw, Int(m.x1 - m.x0) + Int(abs(m.dx)))
                mh = max(mh, Int(m.y1 - m.y0) + Int(abs(m.dy)))
            }
            enc.setComputePipelineState(markPS)
            enc.setTextures([pY, pC, cY, cC, mY, mC, flags], range: 0..<7)
            enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
            enc.setBuffer(counters, offset: 0, index: 1)
            enc.setBytes(&mks, length: MemoryLayout<Marker>.stride * mks.count, index: 2)
            // Two passes: erase ghosts first, draw markers second (in one pass, one marker's ghost erasing could
            // overwrite pixels another marker had drawn)
            for pass in (prm.mkGhost != 0 ? 0 : 1)...1 {
                var ps = Int32(pass)
                enc.setBytes(&ps, length: MemoryLayout<Int32>.stride, index: 3)
                enc.dispatchThreadgroups(MTLSize(width: (mw + 15) / 16, height: (mh + 15) / 16, depth: mks.count), threadsPerThreadgroup: tg)
            }
        }
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(keep) {}
        keep.removeAll()
        // Release the used texture wrappers from the cache right away too (so they do not pile up over hours)
        if let cache { CVMetalTextureCacheFlush(cache, 0) }
        guard cb.status == .completed else { return nil }
        let n = counters.contents().assumingMemoryBound(to: UInt32.self)
        return Counts(edge: Int(n[9]), stat: Int(n[0]), trans: Int(n[1]), sw: Int(n[2]), total: Int(n[3]), big: Int(n[4]), mark: Int(n[5]), text: Int(n[6]),
                      repTried: Int(n[7]), repMoving: Int(n[8]), kernelMS: (cb.gpuEndTime - cb.gpuStartTime) * 1000)
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        int w; int h; int kind;
        int tS; int tSC; int tLoose;
        float alpha; float nz;
        int structMin; int densMin;
        int textY; int textChroma;
        int useT; int ax; int ay; int bx; int by;
        float e0; float e1;
        int useSw; int swSrc; int swMaskP; int swMaskC;
        int bx0; int by0; int bx1; int by1;
        int swY; int swOutY; int swR;
        int countMin;
        int usePP;
        int useMk; int mkCount;
        int tealY; int tealCr; int tealCb;
        int mkWhiteY; int mkGhost;
        float mkE0; float mkE1;
        int useTx; int txCount;
        float txE0; float txE1;
        int txExplain;
        int txY; int txOutY;
        int consR; int consMin;
        int useEdge; int edgeSegW; int edgeSegN;
        int repCap;
    };
    struct Eg { int dx; int dy; };
    struct Mk { int x0; int y0; int x1; int y1; int dx; int dy; int ax; int ay; float g; int ix0; };

    // Luma (0 to 255, video range 16 to 235). RGhA is converted with BT.709
    inline float Y(texture2d<float, access::read> t, int x, int y, constant Params& p) {
        uint2 q = uint2(clamp(x, 0, p.w - 1), clamp(y, 0, p.h - 1));
        float4 v = t.read(q);
        if (p.kind == 0) return v.r * 255.0;
        return 16.0 + 219.0 * dot(v.rgb, float3(0.2126, 0.7152, 0.0722));
    }
    // Two values for comparing color (420v: Cb and Cr 0 to 255; RGhA: R-Y and B-Y on the same scale)
    inline float2 CH(texture2d<float, access::read> t, int x, int y, constant Params& p) {
        if (p.kind == 0) {
            uint2 q = uint2(clamp(x >> 1, 0, p.w / 2 - 1), clamp(y >> 1, 0, p.h / 2 - 1));
            return t.read(q).rg * 255.0;
        }
        uint2 q = uint2(clamp(x, 0, p.w - 1), clamp(y, 0, p.h - 1));
        float3 c = t.read(q).rgb;
        float l = dot(c, float3(0.2126, 0.7152, 0.0722));
        return float2(128.0 + 112.0 * (c.b - l) / 0.9278, 128.0 + 112.0 * (c.r - l) / 0.7874);
    }

    // Each 16x16 threadgroup loads 24x24 (4 pixels around it) into threadgroup memory first (instead of reading the
    // texture dozens of times per pixel)
    #define R 4
    #define T 24

    // Letter-shaped pixel (checked only inside the subtitle-change box): bright (swY) with a dark pixel (outline)
    // within r horizontally or within r vertically. Requiring both cut out the middle of long horizontal and vertical
    // strokes, and the replaced letters came out broken in places
    inline bool textlike(threadgroup half (*t)[T], int lx, int ly, constant Params& p) {
        if (float(t[ly][lx]) < float(p.swY)) return false;
        half o = half(p.swOutY);
        int r = min(p.swR, R);
        for (int k = 1; k <= r; k++) {
            if (t[ly][lx - k] <= o || t[ly][lx + k] <= o || t[ly - k][lx] <= o || t[ly + k][lx] <= o) return true;
        }
        return false;
    }

    // Luma at a fractional position (x, y), bilinear
    inline float Ybil(texture2d<float, access::read> t, float x, float y, constant Params& p) {
        float fx = floor(x), fy = floor(y);
        int ix = int(fx), iy = int(fy);
        float u = x - fx, v = y - fy;
        float a = Y(t, ix, iy, p), b = Y(t, ix + 1, iy, p), c = Y(t, ix, iy + 1, p), d = Y(t, ix + 1, iy + 1, p);
        return mix(mix(a, b, u), mix(c, d, u), v);
    }

    // Moving repeated patterns: is the in-between frame M explained by motion at this pixel? a (half the shift 2a between
    // the real frames) is searched only along the direction n across the pattern's grain (the gradient direction of the
    // 5x5 structure tensor of the mean of the two frames), from consMin to consR pixels in half-pixel steps: a repeated
    // pattern overlaps by chance because of motion across its grain, and motion along the grain does not show in that
    // pattern. Both sides must hold (mean 3x3 luma difference within tS):
    // (1) this spot of M matches both P moved by a (P(x-a)) and C moved back by a (C(x+a)) (the pattern moved in)
    // (2) this pixel's P pattern is in M at x+a and its C pattern in M at x-a (this pixel's pattern moved away)
    // With (1) alone, when a map moved far and the engine dragged static legend text along, leaving only flat background
    // in its place, that background also matched the moved real frames' background, and the letter pixels were taken as
    // a moving pattern. That text is not in M at x±a
    // For sampling (kRep): luma at an integer position and bilinear luma at a fractional position (GPU sampler; outside
    // the picture reads the edge value)
    constexpr sampler bilin(coord::pixel, address::clamp_to_edge, filter::linear);
    inline float YS(texture2d<float, access::sample> t, int x, int y, constant Params& p) {
        uint2 q = uint2(clamp(x, 0, p.w - 1), clamp(y, 0, p.h - 1));
        float4 v = t.read(q);
        if (p.kind == 0) return v.r * 255.0;
        return 16.0 + 219.0 * dot(v.rgb, float3(0.2126, 0.7152, 0.0722));
    }
    inline float YB(texture2d<float, access::sample> t, float x, float y, constant Params& p) {
        float4 v = t.sample(bilin, float2(x + 0.5, y + 0.5));
        if (p.kind == 0) return v.r * 255.0;
        return 16.0 + 219.0 * dot(v.rgb, float3(0.2126, 0.7152, 0.0722));
    }

    inline bool movedAlong(texture2d<float, access::sample> pY, texture2d<float, access::sample> cY, texture2d<float, access::sample> mY,
                           int x, int y, constant Params& p) {
        // Mean of the two frames over 7x7 (5x5 plus one pixel around for the gradient; stored as half, like kFlags'
        // threadgroup memory)
        float av[7][7];
        for (int j = 0; j < 7; j++)
            for (int i = 0; i < 7; i++) av[j][i] = float(half(0.5 * (YS(pY, x + i - 3, y + j - 3, p) + YS(cY, x + i - 3, y + j - 3, p))));
        float jxx = 0, jyy = 0, jxy = 0;
        for (int j = 1; j <= 5; j++)
            for (int i = 1; i <= 5; i++) {
                float gx = 0.5 * (av[j][i + 1] - av[j][i - 1]);
                float gy = 0.5 * (av[j + 1][i] - av[j - 1][i]);
                jxx += gx * gx;
                jyy += gy * gy;
                jxy += gx * gy;
            }
        float th = 0.5 * atan2(2.0 * jxy, jxx - jyy);
        float2 n = float2(cos(th), sin(th));
        float mw[9];
        for (int j = -1; j <= 1; j++)
            for (int i = -1; i <= 1; i++) mw[(j + 1) * 3 + i + 1] = YS(mY, x + i, y + j, p);
        float m0 = mw[4], t = float(p.tS);
        for (int k = 2 * p.consMin; k <= 2 * p.consR; k++) {
            for (int sign = -1; sign <= 1; sign += 2) {
                float2 a = 0.5 * float(sign * k) * n;
                if (abs(m0 - YB(pY, float(x) - a.x, float(y) - a.y, p)) > t || abs(m0 - YB(cY, float(x) + a.x, float(y) + a.y, p)) > t)
                    continue;
                float eP = 0, eC = 0, eF = 0, eB = 0;
                for (int j = -1; j <= 1; j++)
                    for (int i = -1; i <= 1; i++) {
                        float mv = mw[(j + 1) * 3 + i + 1];
                        float xi = float(x + i), yj = float(y + j);
                        eP += abs(mv - YB(pY, xi - a.x, yj - a.y, p));
                        eC += abs(mv - YB(cY, xi + a.x, yj + a.y, p));
                        // The other way too: this pixel's P pattern must be in M at x+a, its C pattern in M at x-a
                        eF += abs(YS(pY, x + i, y + j, p) - YB(mY, xi + a.x, yj + a.y, p));
                        eB += abs(YS(cY, x + i, y + j, p) - YB(mY, xi - a.x, yj - a.y, p));
                    }
                if (eP <= 9.0 * t && eC <= 9.0 * t && eF <= 9.0 * t && eB <= 9.0 * t) return true;
            }
        }
        return false;
    }

    // 1: flags per pixel (1 = static textured pixel candidate, 2 = subtitle-change letter pixel, 4 = nearly the same in
    // both frames, 64 = moving repeated pattern). The 5x5 range is computed horizontally first, then vertically; 3x3
    // sums read precomputed per-pixel values to cut down reads
    kernel void kFlags(texture2d<float, access::read> pY [[texture(0)]],
                       texture2d<float, access::read> pC [[texture(1)]],
                       texture2d<float, access::read> cY [[texture(2)]],
                       texture2d<float, access::read> cC [[texture(3)]],
                       texture2d<uint, access::write> flags [[texture(4)]],
                       texture2d<float, access::read> ppY [[texture(5)]],
                       texture2d<float, access::read> mYr [[texture(6)]],
                       texture2d<float, access::read> mCr [[texture(7)]],
                       constant Params& p [[buffer(0)]],
                       device atomic_uint* counters [[buffer(1)]],
                       constant Mk* mk [[buffer(2)]],
                       constant Mk* tx [[buffer(4)]],
                       device uint* repList [[buffer(5)]],
                       uint2 gid [[thread_position_in_grid]],
                       uint2 lid [[thread_position_in_threadgroup]],
                       uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup half tp[T][T], tc[T][T], ta[T][T], td[T][T], tgr[T][T];
        threadgroup half rmn[T][16], rmx[T][16];
        threadgroup half tet[18][18];
        int li = int(lid.y * 16 + lid.x);
        int ox = int(tgid.x) * 16 - R, oy = int(tgid.y) * 16 - R;
        for (int k = li; k < T * T; k += 256) {
            int ty = k / T, tx = k % T;
            float a = Y(pY, ox + tx, oy + ty, p), c = Y(cY, ox + tx, oy + ty, p);
            tp[ty][tx] = half(a);
            tc[ty][tx] = half(c);
            ta[ty][tx] = half(0.5 * (a + c));
            td[ty][tx] = half(abs(a - c));
        }
        if (p.usePP != 0) {
            // During a pan: difference between the frame before P and P (18x18 including one line around)
            for (int k = li; k < 18 * 18; k += 256) {
                int ty = k / 18, tx = k % 18;
                int xx = ox + R - 1 + tx, yy = oy + R - 1 + ty;
                tet[ty][tx] = half(abs(Y(ppY, xx, yy, p) - Y(pY, xx, yy, p)));
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // Per-pixel gradient (inside one line) and horizontal 5-pixel minimum and maximum (rows R-2 to R+17 are needed)
        for (int k = li; k < (T - 2) * (T - 2); k += 256) {
            int ty = k / (T - 2) + 1, tx = k % (T - 2) + 1;
            tgr[ty][tx] = half(0.5 * (abs(float(ta[ty][tx + 1]) - float(ta[ty][tx - 1])) + abs(float(ta[ty + 1][tx]) - float(ta[ty - 1][tx]))));
        }
        for (int k = li; k < 20 * 16; k += 256) {
            int ty = k / 16 + R - 2, cx = k % 16;
            half mn = ta[ty][cx + R - 2], mx = mn;
            for (int i = -1; i <= 2; i++) {
                half v = ta[ty][cx + R + i];
                mn = min(mn, v);
                mx = max(mx, v);
            }
            rmn[ty][cx] = mn;
            rmx[ty][cx] = mx;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int x = int(gid.x), y = int(gid.y);
        if (x >= p.w || y >= p.h) return;
        int lx = int(lid.x) + R, ly = int(lid.y) + R;
        float d0 = float(td[ly][lx]);
        bool inBox = p.useSw != 0 && x >= p.bx0 && x < p.bx1 && y >= p.by0 && y < p.by1;
        uint f = 0;
        if (inBox && ((p.swMaskP != 0 && textlike(tp, lx, ly, p)) || (p.swMaskC != 0 && textlike(tc, lx, ly, p)))) f |= 2;
        if (p.useMk != 0) {
            // Only around moving markers (the marker box and that box moved to C, with an 8-pixel margin):
            // 8 = P cyan pixel, 16 = P white text pixel (dark outline within 7x7), 32 = M cyan ghost pixel (loose)
            bool near = false;
            for (int i = 0; i < p.mkCount; i++) {
                Mk m = mk[i];
                if (x >= min(m.x0, m.x0 + m.dx) - 8 && x < max(m.x1, m.x1 + m.dx) + 8 &&
                    y >= min(m.y0, m.y0 + m.dy) - 8 && y < max(m.y1, m.y1 + m.dy) + 8) { near = true; break; }
            }
            if (near) {
                float yp = float(tp[ly][lx]);
                float2 c0 = CH(pC, x, y, p);
                if (yp >= float(p.tealY) && c0.y <= float(p.tealCr) && c0.x >= float(p.tealCb)) f |= 8;
                if (yp >= float(p.mkWhiteY) && abs(c0.x - 128.0) <= 22.0 && abs(c0.y - 128.0) <= 22.0) {
                    half mn7 = tp[ly][lx];
                    for (int j = -3; j <= 3; j++)
                        for (int i = -3; i <= 3; i++) mn7 = min(mn7, tp[ly + j][lx + i]);
                    if (float(mn7) <= float(p.mkWhiteY - 70)) f |= 16;
                }
                float ym = Y(mYr, x, y, p);
                float2 cm = CH(mCr, x, y, p);
                if (ym >= 90.0 && cm.y <= 116.0 && cm.x >= 112.0) f |= 32;
            }
        }
        // Around moving text rows (the P box and that box moved to C, with a 4-pixel margin): when the row's shift
        // explains the pixel (C pixel = P pixel before the shift, or P pixel = C pixel after the shift), it is not taken
        // as static (1) or as a subtitle-change letter (2). When a row moved a little, pixels where the P and C positions
        // overlap (horizontal strokes) were taken as static and pinned at the P position (letters broken and doubled), and
        // inside the subtitle band whole letter shapes were left at the P position as a subtitle change
        uint keep = ~0u;
        if (p.useTx != 0) {
            for (int i = 0; i < p.txCount; i++) {
                Mk m = tx[i];
                if (x >= min(m.x0, m.x0 + m.dx) - 4 && x < max(m.x1, m.x1 + m.dx) + 4 &&
                    y >= min(m.y0, m.y0 + m.dy) - 4 && y < max(m.y1, m.y1 + m.dy) + 4) {
                    // Text fading in or out changes brightness by a factor of g
                    float e1 = abs(float(tc[ly][lx]) - m.g * Y(pY, x - m.dx, y - m.dy, p));
                    float e2 = abs(float(tp[ly][lx]) - Y(cY, x + m.dx, y + m.dy, p) / m.g);
                    if (min(e1, e2) <= float(p.txExplain)) { keep = ~3u; break; }
                }
            }
        }
        f &= keep;
        // Pixels that differ a lot between the frames (moving areas) need nothing more
        if (d0 > float(p.tLoose)) {
            flags.write(uint4(f, 0, 0, 0), gid);
            return;
        }
        float2 pc = CH(pC, x, y, p), cc = CH(cC, x, y, p);
        float dc = max(abs(pc.x - cc.x), abs(pc.y - cc.y));
        if (dc <= 2.0 * float(p.tSC)) f |= 4;
        if (d0 > float(p.tS) || dc > float(p.tSC)) {
            flags.write(uint4(f, 0, 0, 0), gid);
            return;
        }
        half mn = rmn[ly - 2][lid.x], mx = rmx[ly - 2][lid.x];
        for (int j = -1; j <= 2; j++) {
            mn = min(mn, rmn[ly + j][lid.x]);
            mx = max(mx, rmx[ly + j][lid.x]);
        }
        float S = 0, G = 0, dmax3 = 0;
        for (int j = -1; j <= 1; j++) {
            for (int i = -1; i <= 1; i++) {
                float dv = float(td[ly + j][lx + i]);
                S += dv;
                dmax3 = max(dmax3, dv);
                G += float(tgr[ly + j][lx + i]);
            }
        }
        float a0 = float(ta[ly][lx]);
        float2 ac = 0.5 * (pc + cc);
        bool neutral = abs(ac.x - 128.0) <= float(p.textChroma) && abs(ac.y - 128.0) <= float(p.textChroma);
        bool still = S <= p.alpha * G + 9.0 * p.nz && dmax3 <= float(p.tS);
        bool textStatic = a0 >= float(p.textY) && neutral && d0 <= 0.5 * float(p.tS);
        // During a pan a static pixel must also match the frame before P (three frames). Moving place names and lines
        // that overlapped by chance in two frames were taken as static and the name strokes broke. Text and crosshairs
        // fixed to the screen stay the same in all three.
        // Only this pixel is checked (checking around it dropped the edges of a crosshair over the moving map)
        bool ppMoved = p.usePP != 0 && float(tet[int(lid.y) + 1][int(lid.x) + 1]) > float(p.tS);
        // During a pan the texture (luma range) is also taken over 3x3. Over 5x5, flat background 2 pixels from a moving
        // stroke was background in both frames and taken as static, covering a place name that should pass through it
        float range = float(mx - mn);
        if (p.useT != 0) {
            half n3 = ta[ly][lx], x3 = n3;
            for (int j = -1; j <= 1; j++)
                for (int i = -1; i <= 1; i++) {
                    n3 = min(n3, ta[ly + j][lx + i]);
                    x3 = max(x3, ta[ly + j][lx + i]);
                }
            range = float(x3 - n3);
        }
        if (range >= float(p.structMin) && (still || textStatic) && !ppMoved) {
            // Moving repeated pattern (railing bars, double road lines): when a pattern repeated like railing bars moves
            // by its period, the two real frames are the same there by chance and pass the static check above. Replacing
            // the in-between pixel with the mean of the two (where a bar used to be) punched dotted holes between the bars
            // the interpolation had drawn half a period away (the shift varies a little from place to place, so only
            // scattered pixels matched). Two real frames alone cannot tell "static" from "moved by one period", but the
            // interpolation knows the motion from the larger picture around and draws the pixel moved halfway.
            // So when M differs from the mean of the two by more than tS and another motion explains M (movedAlong), the
            // pixel is not static (64). Pixels where background passed over static text and the engine dragged the text
            // along are not explained that way (two layers, only one frame matching, or the text not where it moved to).
            // Here the pixel stays static, and if M differs from the mean of the two by more than tS it goes into the list
            // to search (the search is in kRep)
            f |= 1;
            if (p.consR > 0 && abs(Y(mYr, x, y, p) - a0) > float(p.tS)) {
                uint i = atomic_fetch_add_explicit(&counters[7], 1u, memory_order_relaxed);
                if (i < uint(p.repCap)) repList[i] = uint(x) | (uint(y) << 16);
            }
        }
        flags.write(uint4(f & keep, 0, 0, 0), gid);
    }

    // Moving repeated patterns: the number of kRep threadgroups (64 pixels each) from the count kFlags gathered
    kernel void kRepArgs(constant Params& p [[buffer(0)]],
                         device atomic_uint* counters [[buffer(1)]],
                         device uint* args [[buffer(6)]]) {
        uint n = min(atomic_load_explicit(&counters[7], memory_order_relaxed), uint(p.repCap));
        args[0] = (n + 63) / 64;
        args[1] = 1;
        args[2] = 1;
    }

    // Moving repeated patterns: for each listed pixel (a static candidate whose M differs from the mean of the two frames
    // by more than tS), if movedAlong holds, drop it from the static pixels (1) and set 64 (kBlend then does no static
    // repair there)
    kernel void kRep(texture2d<float, access::sample> pY [[texture(0)]],
                     texture2d<float, access::sample> cY [[texture(1)]],
                     texture2d<float, access::sample> mY [[texture(2)]],
                     texture2d<uint, access::read_write> flags [[texture(3)]],
                     constant Params& p [[buffer(0)]],
                     device atomic_uint* counters [[buffer(1)]],
                     device const uint* repList [[buffer(5)]],
                     uint gi [[thread_position_in_grid]]) {
        uint n = min(atomic_load_explicit(&counters[7], memory_order_relaxed), uint(p.repCap));
        if (gi >= n) return;
        uint v = repList[gi];
        int x = int(v & 0xffffu), y = int(v >> 16);
        if (!movedAlong(pY, cY, mY, x, y, p)) return;
        uint2 q = uint2(x, y);
        uint f = flags.read(q).r;
        flags.write(uint4((f & ~1u) | 64u, 0, 0, 0), q);
        atomic_fetch_add_explicit(&counters[8], 1u, memory_order_relaxed);
    }

    // Chroma (Cb and Cr, 0 to 1) at a fractional chroma-plane position (x, y), bilinear
    inline float2 Cbil(texture2d<float, access::read> t, float x, float y, constant Params& p) {
        int cw = p.w / 2, chh = p.h / 2;
        float fx = floor(x), fy = floor(y);
        int ix = int(fx), iy = int(fy);
        float u = x - fx, v = y - fy;
        uint2 q00 = uint2(clamp(ix, 0, cw - 1), clamp(iy, 0, chh - 1)), q10 = uint2(clamp(ix + 1, 0, cw - 1), clamp(iy, 0, chh - 1));
        uint2 q01 = uint2(clamp(ix, 0, cw - 1), clamp(iy + 1, 0, chh - 1)), q11 = uint2(clamp(ix + 1, 0, cw - 1), clamp(iy + 1, 0, chh - 1));
        return mix(mix(t.read(q00).rg, t.read(q10).rg, u), mix(t.read(q01).rg, t.read(q11).rg, u), v);
    }

    // Top and bottom edge rows: Apple's low-latency interpolation (1920x1080) reads outside the top and bottom of the
    // picture as 0 (luma 0, chroma 0 = green) when it makes the in-between frame. Even with two identical frames the
    // bottom two luma rows come out 13 to 19 darker and the bottom chroma row is pulled toward 0 (a green line), and with
    // vertical motion the rows that come in from or go out past the edge (half the shift) are mixed with 0. Left and
    // right edges and 1280x720 are clean, and the values in the padding rows of our buffers make no difference. The
    // in-between content of those rows lies in P moved halfway (P(x-a)) or C moved back halfway (C(x+a)), whichever is
    // inside the picture, so it is filled from there (their mean when both are inside). a is half the edge band motion
    // MidFixer measured per horizontal segment (linear between segment centers). Rows filled: in the top band |a.y|
    // rounded up, in the bottom band 2 more (rows that break even without motion)
    kernel void kEdge(texture2d<float, access::read> pY [[texture(0)]],
                      texture2d<float, access::read> pC [[texture(1)]],
                      texture2d<float, access::read> cY [[texture(2)]],
                      texture2d<float, access::read> cC [[texture(3)]],
                      texture2d<float, access::read_write> mY [[texture(4)]],
                      texture2d<float, access::read_write> mC [[texture(5)]],
                      constant Params& p [[buffer(0)]],
                      device atomic_uint* counters [[buffer(1)]],
                      constant Eg* eg [[buffer(7)]],
                      uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), r = int(gid.y), e = int(gid.z);  // e: 0 = top band, 1 = bottom band
        if (x >= p.w || r >= p.h / 2) return;
        int y = e == 0 ? r : p.h - 1 - r;
        float fs = (float(x) + 0.5) / float(p.edgeSegW) - 0.5;
        int s0 = clamp(int(floor(fs)), 0, p.edgeSegN - 1), s1 = min(s0 + 1, p.edgeSegN - 1);
        float u = clamp(fs - float(s0), 0.0, 1.0);
        Eg g0 = eg[e * p.edgeSegN + s0], g1 = eg[e * p.edgeSegN + s1];
        float2 a = 0.5 * mix(float2(g0.dx, g0.dy), float2(g1.dx, g1.dy), u);
        int nb = int(ceil(abs(a.y) - 0.001)) + (e == 1 ? 2 : 0);
        if (r >= nb) return;
        float yp = float(y) - a.y, yc = float(y) + a.y;
        bool inP = yp >= 0.0 && yp <= float(p.h - 1), inC = yc >= 0.0 && yc <= float(p.h - 1);
        if (!inP && !inC) return;
        float wP = inP ? (inC ? 0.5 : 1.0) : 0.0, wC = 1.0 - wP;
        float m0 = mY.read(uint2(x, y)).r * 255.0;
        float v = wP * Ybil(pY, float(x) - a.x, yp, p) + wC * Ybil(cY, float(x) + a.x, yc, p);
        mY.write(float4(v / 255.0, 0, 0, 1), uint2(x, y));
        if (abs(v - m0) > float(p.countMin)) atomic_fetch_add_explicit(&counters[9], 1u, memory_order_relaxed);
        // Chroma plane: the pixel at an even column and even row fills the one chroma sample of its 2x2 (the chroma plane
        // is half size, so the shift is half too)
        if ((x & 1) != 0 || (y & 1) != 0) return;
        float cx = float(x / 2), cy = float(y / 2);
        float2 cv = wP * Cbil(pC, cx - 0.5 * a.x, cy - 0.5 * a.y, p) + wC * Cbil(cC, cx + 0.5 * a.x, cy + 0.5 * a.y, p);
        mC.write(float4(cv, 0, 1), uint2(x / 2, y / 2));
    }

    // Is a pixel of text fixed to the screen (static textured pixel) at q or 2 pixels away horizontally or vertically
    inline bool staticNear(texture2d<uint, access::read> flags, int2 q, constant Params& p) {
        const int2 o[5] = { int2(0, 0), int2(2, 0), int2(-2, 0), int2(0, 2), int2(0, -2) };
        for (int i = 0; i < 5; i++) {
            int2 r = clamp(q + o[i], int2(0), int2(p.w - 1, p.h - 1));
            if ((flags.read(uint2(r)).r & 1u) != 0) return true;
        }
        return false;
    }

    // 2: choose the weights and blend (luma; all of RGB for RGhA). The 420v chroma plane is blended in the same
    // threadgroup with the 2x2 mean weight. 9x9 counts and 3x3 and 7x7 presence are counted horizontally first, then
    // vertically. If no flag is set around the threadgroup and there is no pan, nothing is done
    kernel void kBlend(texture2d<float, access::read> pY [[texture(0)]],
                       texture2d<float, access::read> pC [[texture(1)]],
                       texture2d<float, access::read> cY [[texture(2)]],
                       texture2d<float, access::read> cC [[texture(3)]],
                       texture2d<float, access::read_write> mY [[texture(4)]],
                       texture2d<float, access::read_write> mC [[texture(5)]],
                       texture2d<uint, access::read> flags [[texture(6)]],
                       constant Params& p [[buffer(0)]],
                       device atomic_uint* counters [[buffer(1)]],
                       uint2 gid [[thread_position_in_grid]],
                       uint2 lid [[thread_position_in_threadgroup]],
                       uint2 tgid [[threadgroup_position_in_grid]]) {
        threadgroup uchar tf[T][T];
        threadgroup uchar hc[T][16];
        threadgroup half te[18][18];
        threadgroup half4 tw[16][16];
        threadgroup atomic_uint local[6];
        int li = int(lid.y * 16 + lid.x);
        if (li < 6) atomic_store_explicit(&local[li], 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int ox = int(tgid.x) * 16 - R, oy = int(tgid.y) * 16 - R;
        uint orv = 0;
        for (int k = li; k < T * T; k += 256) {
            int ty = k / T, tx = k % T;
            uint g = flags.read(uint2(clamp(ox + tx, 0, p.w - 1), clamp(oy + ty, 0, p.h - 1))).r;
            tf[ty][tx] = uchar(g);
            orv |= g;
        }
        if ((orv & 3u) != 0) atomic_fetch_or_explicit(&local[5], orv & 3u, memory_order_relaxed);
        if (p.useT != 0) {
            // Luma difference between P moved and C moved back (18x18 including one line around)
            for (int k = li; k < 18 * 18; k += 256) {
                int ty = k / 18, tx = k % 18;
                int xx = ox + R - 1 + tx, yy = oy + R - 1 + ty;
                te[ty][tx] = half(abs(Y(pY, xx - p.ax, yy - p.ay, p) - Y(cY, xx + p.bx, yy + p.by, p)));
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (atomic_load_explicit(&local[5], memory_order_relaxed) == 0u && p.useT == 0) return;
        // Horizontal: count (9 pixels, low 4 bits), static pixel within 3 (16), change letter pixel within 7 (32)
        for (int k = li; k < T * 16; k += 256) {
            int ty = k / 16, cx = k % 16;
            uint cnt = 0;
            bool nr = false, sw = false;
            for (int i = 0; i <= 8; i++) {
                uint g = tf[ty][cx + i];
                if ((g & 1u) != 0) {
                    cnt++;
                    if (i >= 3 && i <= 5) nr = true;
                }
                if ((g & 2u) != 0 && i >= 1 && i <= 7) sw = true;
            }
            hc[ty][cx] = uchar(cnt | (nr ? 16u : 0u) | (sw ? 32u : 0u));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int x = int(gid.x), y = int(gid.y);
        bool inside = x < p.w && y < p.h;
        half4 wv = half4(0);
        if (inside) {
            int lx = int(lid.x) + R, ly = int(lid.y) + R;
            uint f0 = tf[ly][lx];
            int cnt = 0;
            bool near = false, sw = false;
            for (int j = -4; j <= 4; j++) {
                uint h = hc[ly + j][lid.x];
                cnt += int(h & 15u);
                if (abs(j) <= 1 && (h & 16u) != 0) near = true;
                if (abs(j) <= 3 && (h & 32u) != 0) sw = true;
            }
            // During a pan, pixels within 4 pixels of static text (many static textured pixels in 9x9) that are nearly
            // the same in both frames also count as static. Flat areas such as the inside of an icon have no texture and
            // are not static; a moved picture that matched there by chance stamped fragments of the icon outline
            bool wantS = (f0 & 4u) != 0 && (f0 & 64u) == 0 && cnt >= p.densMin && (near || p.useT != 0);
            if (wantS || sw || p.useT != 0) {
                float4 m = mY.read(gid);
                float4 P = pY.read(gid), C = cY.read(gid);
                float pv = p.kind == 0 ? P.r * 255.0 : 16.0 + 219.0 * dot(P.rgb, float3(0.2126, 0.7152, 0.0722));
                float cv = p.kind == 0 ? C.r * 255.0 : 16.0 + 219.0 * dot(C.rgb, float3(0.2126, 0.7152, 0.0722));
                float wS = 0;
                if (wantS) wS = clamp((float(p.tLoose) - abs(pv - cv)) / float(max(1, p.tLoose - p.tS)), 0.0, 1.0);
                float wT = 0, only = 0;
                float4 base = m;
                // The pan composite is used only where the pixel changes a lot between the frames (the map moves
                // underneath). Where the frames are similar the interpolated value stays: text in translucent boxes (the
                // map showing through changes it a little) was covered by moved background, and place-name strokes
                // passing a spot that is background in both frames were erased. The interpolation got those right.
                // (The weight rises from 0 to 1 between differences of 1.5 tLoose and 2.5 tLoose, so edges get no
                // dotted pattern)
                float gC = clamp((abs(pv - cv) - 1.5 * float(p.tLoose)) / float(p.tLoose), 0.0, 1.0);
                if (p.useT != 0 && wS < 1.0 && gC > 0) {
                    uint2 qa = uint2(clamp(x - p.ax, 0, p.w - 1), clamp(y - p.ay, 0, p.h - 1));
                    uint2 qb = uint2(clamp(x + p.bx, 0, p.w - 1), clamp(y + p.by, 0, p.h - 1));
                    // If one of the moved samples lands on text fixed to the screen (static pixels), that sample is not
                    // map → use only the other one. This covers text ghosts the interpolation left around static text
                    // with map background
                    bool sA = staticNear(flags, int2(qa), p), sB = staticNear(flags, int2(qb), p);
                    if (sA != sB) {
                        wT = (1.0 - wS) * gC;
                        only = sA ? 1.0 : -1.0;
                        base = mix(base, sA ? cY.read(qb) : pY.read(qa), wT);
                    } else if (!(sA && sB)) {
                        float e = 0;
                        int ex = int(lid.x) + 1, ey = int(lid.y) + 1;
                        for (int j = -1; j <= 1; j++)
                            for (int i = -1; i <= 1; i++)
                                e += float(te[ey + j][ex + i]);
                        e /= 9.0;
                        wT = clamp((p.e1 - e) / max(0.001, p.e1 - p.e0), 0.0, 1.0) * (1.0 - wS) * gC;
                        if (wT > 0) base = mix(base, 0.5 * (pY.read(qa) + cY.read(qb)), wT);
                    }
                }
                float wSw = sw ? 1.0 : 0.0;
                float4 o = mix(base, 0.5 * (P + C), wS);
                float4 o1 = o;
                if (wSw > 0) o = mix(o, p.swSrc == 0 ? P : C, wSw);
                o.a = m.a;
                if (wS > 0 || wT > 0 || wSw > 0) mY.write(o, gid);
                wv = half4(wS, wT, wSw, only);
                // Count changed pixels (by luma). Gathered in the threadgroup first, then added once
                float3 k3 = float3(0.2126, 0.7152, 0.0722);
                float scale = p.kind == 0 ? 255.0 : 219.0;
                float lm = p.kind == 0 ? m.r : dot(m.rgb, k3);
                float lo = p.kind == 0 ? o.r : dot(o.rgb, k3);
                float lb = p.kind == 0 ? base.r : dot(base.rgb, k3);
                float lo1 = p.kind == 0 ? o1.r : dot(o1.rgb, k3);
                float cm = float(p.countMin);
                float dl = abs(lo - lm) * scale;
                if (dl > cm) {
                    atomic_fetch_add_explicit(&local[3], 1u, memory_order_relaxed);
                    if (dl > 48.0) atomic_fetch_add_explicit(&local[4], 1u, memory_order_relaxed);
                    if (wSw > 0 && abs(lo - lo1) * scale > cm) atomic_fetch_add_explicit(&local[2], 1u, memory_order_relaxed);
                    else if (wS > 0 && abs(lo1 - lb) * scale > cm) atomic_fetch_add_explicit(&local[0], 1u, memory_order_relaxed);
                    else if (wT > 0) atomic_fetch_add_explicit(&local[1], 1u, memory_order_relaxed);
                }
            }
        }
        tw[lid.y][lid.x] = wv;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (li < 5) {
            uint v = atomic_load_explicit(&local[li], memory_order_relaxed);
            if (v > 0) atomic_fetch_add_explicit(&counters[li], v, memory_order_relaxed);
        }
        // 420v chroma plane: the thread at each even position handles one 2x2 group
        if (p.kind != 0 || !inside || (lid.x & 1u) != 0 || (lid.y & 1u) != 0) return;
        float4 ws = 0.25 * float4(tw[lid.y][lid.x] + tw[lid.y][lid.x + 1] + tw[lid.y + 1][lid.x] + tw[lid.y + 1][lid.x + 1]);
        if (ws.x <= 0 && ws.y <= 0 && ws.z <= 0) return;
        int cw = p.w / 2, ch = p.h / 2;
        uint2 cq = gid / 2;
        if (int(cq.x) >= cw || int(cq.y) >= ch) return;
        float4 m = mC.read(cq), P = pC.read(cq), C = cC.read(cq);
        float4 base = m;
        if (ws.y > 0) {
            // Color moved halfway (the chroma plane is half size, so the shift is half, rounded). Where luma used only
            // one side, color does too
            int ax = (p.ax >= 0 ? p.ax + 1 : p.ax - 1) / 2, ay = (p.ay >= 0 ? p.ay + 1 : p.ay - 1) / 2;
            int bx = (p.bx >= 0 ? p.bx + 1 : p.bx - 1) / 2, by = (p.by >= 0 ? p.by + 1 : p.by - 1) / 2;
            float4 sa = pC.read(uint2(clamp(int(cq.x) - ax, 0, cw - 1), clamp(int(cq.y) - ay, 0, ch - 1)));
            float4 sb = cC.read(uint2(clamp(int(cq.x) + bx, 0, cw - 1), clamp(int(cq.y) + by, 0, ch - 1)));
            float4 sv = ws.w > 0.5 ? sb : (ws.w < -0.5 ? sa : 0.5 * (sa + sb));
            base = mix(base, sv, ws.y);
        }
        float4 o = mix(base, 0.5 * (P + C), ws.x);
        if (ws.z > 0) o = mix(o, p.swSrc == 0 ? P : C, ws.z);
        mC.write(o, cq);
    }

    // Is a bright text pixel (at least txY) within 2 pixels of q horizontally or vertically (letter body and outline)
    inline bool brightNear(texture2d<float, access::read> t, int2 q, constant Params& p) {
        const int2 o[9] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(2, 0), int2(-2, 0), int2(0, 1), int2(0, -1), int2(0, 2), int2(0, -2) };
        for (int i = 0; i < 9; i++)
            if (Y(t, q.x + o[i].x, q.y + o[i].y, p) >= float(p.txY)) return true;
        return false;
    }
    // Is q a letter stroke (bright, with a dark outline within 4 pixels both left and right, or both above and below)
    inline bool strokeAt(texture2d<float, access::read> t, int2 q, constant Params& p) {
        if (Y(t, q.x, q.y, p) < float(p.txY)) return false;
        bool l = false, r = false, u = false, d = false;
        float o = float(p.txOutY);
        for (int k = 1; k <= 4; k++) {
            l = l || Y(t, q.x - k, q.y, p) <= o;
            r = r || Y(t, q.x + k, q.y, p) <= o;
            u = u || Y(t, q.x, q.y - k, p) <= o;
            d = d || Y(t, q.x, q.y + k, p) <= o;
        }
        return (l && r) || (u && d);
    }

    // Moving text rows (420v only). One thread per pixel of the halfway box (the P box moved by (ax, ay)), z = row index.
    // - Text area (a bright text pixel within 2 pixels of P moved halfway or C moved back halfway): their average (letter
    //   body and outline). Only pixels that differ a lot are blended less
    // - Elsewhere: the average where the two moved samples match in 3x3 (icons and translucent background moving with
    //   the row), the interpolated value where they do not (background moving differently).
    //   Text ghosts the interpolation left at the P or C position (a letter stroke in only one real frame there) are
    //   erased with the other real frame's value
    // The 4 pixels at the box edge are blended in gradually
    kernel void kTextMv(texture2d<float, access::read> pY [[texture(0)]],
                        texture2d<float, access::read> pC [[texture(1)]],
                        texture2d<float, access::read> cY [[texture(2)]],
                        texture2d<float, access::read> cC [[texture(3)]],
                        texture2d<float, access::read_write> mY [[texture(4)]],
                        texture2d<float, access::read_write> mC [[texture(5)]],
                        constant Params& p [[buffer(0)]],
                        device atomic_uint* counters [[buffer(1)]],
                        constant Mk* tx [[buffer(4)]],
                        uint3 gid [[thread_position_in_grid]]) {
        if (int(gid.z) >= p.txCount) return;
        Mk m = tx[gid.z];
        int bx0 = m.x0 + m.ax, by0 = m.y0 + m.ay, bx1 = m.x1 + m.ax, by1 = m.y1 + m.ay;
        int x = bx0 + int(gid.x), y = by0 + int(gid.y);
        if (x >= bx1 || y >= by1 || x < 0 || y < 0 || x >= p.w || y >= p.h) return;
        int2 q = int2(x, y);
        int2 sa = q - int2(m.ax, m.ay);
        int2 sb = q + int2(m.dx - m.ax, m.dy - m.ay);
        int2 lim = int2(p.w - 1, p.h - 1);
        int2 ca = clamp(sa, int2(0), lim), cbq = clamp(sb, int2(0), lim);
        float a = pY.read(uint2(ca)).r, b = cY.read(uint2(cbq)).r;
        // Matching ignores the brightness change (g) (text fading in: the in-between frame is midway between the two)
        float sg = sqrt(m.g);
        float edge = clamp(float(min(min(x - bx0, bx1 - 1 - x), min(y - by0, by1 - 1 - y)) + 1) / 4.0, 0.0, 1.0);
        float w = 0;
        bool cov = sa.x >= m.ix0 && (brightNear(pY, ca, p) || brightNear(cY, cbq, p));
        if (cov) {
            // Text area: background shows through behind the outline and can differ between the frames, so only this
            // pixel is checked, generously, instead of a 3x3 match (with a 3x3 match, a bright object passing behind
            // left the interpolation's doubled letters in place)
            float d1 = abs(sg * a * 255.0 - b * 255.0 / sg);
            w = clamp((96.0 - d1) / 48.0, 0.0, 1.0);
        } else {
            float e = 0;
            for (int j = -1; j <= 1; j++)
                for (int i = -1; i <= 1; i++)
                    e += abs(sg * Y(pY, sa.x + i, sa.y + j, p) - Y(cY, sb.x + i, sb.y + j, p) / sg);
            e /= 9.0;
            w = clamp((p.txE1 - e) / max(0.001, p.txE1 - p.txE0), 0.0, 1.0);
        }
        w *= edge;
        float m0 = mY.read(uint2(q)).r;
        float target = 0.5 * (a + b);
        float2 ct = float2(0);
        bool even = (x & 1) == 0 && (y & 1) == 0;
        if (even) ct = 0.5 * (pC.read(uint2(ca / 2)).rg + cC.read(uint2(cbq / 2)).rg);
        if (!cov && w < 1.0 && m0 * 255.0 >= float(p.txY) - 30.0) {
            // Ghost: if this pixel is a letter stroke only in P (or only in C), the interpolation dragged that frame's
            // text along → use the other real frame's value
            bool sP = strokeAt(pY, q, p), sC = strokeAt(cY, q, p);
            if (sP != sC) {
                float gw = (1.0 - w) * edge;
                target = mix(target, sP ? cY.read(uint2(q)).r : pY.read(uint2(q)).r, gw / max(0.001, w + gw));
                if (even) ct = mix(ct, (sP ? cC.read(uint2(q / 2)) : pC.read(uint2(q / 2))).rg, gw / max(0.001, w + gw));
                w = w + gw;
            }
        }
        if (w <= 0.0) return;
        float o = mix(m0, target, w);
        mY.write(float4(o, 0, 0, 1), uint2(q));
        if (even) {
            float4 mc = mC.read(uint2(q / 2));
            mC.write(float4(mix(mc.rg, ct, w), 0, 1), uint2(q / 2));
        }
        if (abs(o - m0) * 255.0 > float(p.countMin)) atomic_fetch_add_explicit(&counters[6], 1u, memory_order_relaxed);
    }

    // Are any of the flag bits set within r of q
    inline bool anyBits(texture2d<uint, access::read> flags, int2 q, int r, uint bits, constant Params& p) {
        for (int j = -r; j <= r; j++)
            for (int i = -r; i <= r; i++) {
                int2 t = clamp(q + int2(i, j), int2(0), int2(p.w - 1, p.h - 1));
                if ((flags.read(uint2(t)).r & bits) != 0u) return true;
            }
        return false;
    }
    inline bool inMk(int2 q, Mk m) { return q.x >= m.x0 && q.x < m.x1 && q.y >= m.y0 && q.y < m.y1; }

    // 3: moving markers (420v only). One thread per pixel of (P box ∪ C box), z = marker index. pass 0 = erase ghosts,
    // 1 = draw
    kernel void kMark(texture2d<float, access::read> pY [[texture(0)]],
                      texture2d<float, access::read> pC [[texture(1)]],
                      texture2d<float, access::read> cY [[texture(2)]],
                      texture2d<float, access::read> cC [[texture(3)]],
                      texture2d<float, access::read_write> mY [[texture(4)]],
                      texture2d<float, access::read_write> mC [[texture(5)]],
                      texture2d<uint, access::read> flags [[texture(6)]],
                      constant Params& p [[buffer(0)]],
                      device atomic_uint* counters [[buffer(1)]],
                      constant Mk* mk [[buffer(2)]],
                      constant int& pass [[buffer(3)]],
                      uint3 gid [[thread_position_in_grid]]) {
        if (int(gid.z) >= p.mkCount) return;
        Mk m = mk[gid.z];
        int ux0 = min(m.x0, m.x0 + m.dx), uy0 = min(m.y0, m.y0 + m.dy);
        int ux1 = max(m.x1, m.x1 + m.dx), uy1 = max(m.y1, m.y1 + m.dy);
        int x = ux0 + int(gid.x), y = uy0 + int(gid.y);
        if (x >= ux1 || y >= uy1 || x < 0 || y < 0 || x >= p.w || y >= p.h) return;
        int2 q = int2(x, y);
        int2 sa = q - int2(m.ax, m.ay);                       // where to read in P
        int2 sb = q + int2(m.dx - m.ax, m.dy - m.ay);         // where to read in C
        int2 lim = int2(p.w - 1, p.h - 1);
        sa = clamp(sa, int2(0), lim);
        sb = clamp(sb, int2(0), lim);
        bool even = (x & 1) == 0 && (y & 1) == 0;
        float m0 = mY.read(uint2(q)).r;
        float o;
        // Marker at the halfway position: the P marker shape (2 pixels around cyan, 1 pixel around white text)
        bool inS = inMk(sa, m);
        bool ft = inS && anyBits(flags, sa, 2, 8u, p);
        bool fw = inS && !ft && anyBits(flags, sa, 1, 16u, p);
        if (ft || fw) {
            if (pass == 0) return;  // drawing happens in the second pass
            float a = pY.read(uint2(sa)).r, b = cY.read(uint2(sb)).r;
            float2 ca = pC.read(uint2(sa / 2)).rg, cb = cC.read(uint2(sb / 2)).rg;
            float dd = abs(a - b) * 255.0 + 0.5 * 255.0 * (abs(ca.x - cb.x) + abs(ca.y - cb.y));
            float wa = clamp((p.mkE1 - dd) / max(0.001, p.mkE1 - p.mkE0), 0.0, 1.0);
            if (ft) {
                // Cyan marker: the average where the two frames match, otherwise P (brings back a marker the
                // interpolation erased)
                o = a * (1.0 - 0.5 * wa) + b * 0.5 * wa;
                mY.write(float4(o, 0, 0, 1), uint2(q));
                if (even) mC.write(float4(ca * (1.0 - 0.5 * wa) + cb * 0.5 * wa, 0, 1), uint2(q / 2));
            } else {
                // White text (distance and the like): only where the two frames match, or both moved samples are bright
                // text pixels (text moving with the marker, even if compression or a changing number makes it differ a
                // little). Static subtitles and prompts caught in the box stay as they are, because the moved C sample
                // is not text
                float wy = float(p.mkWhiteY) / 255.0;
                if (a >= wy && b >= wy) wa = max(wa, 1.0);
                if (wa <= 0.0) return;
                o = mix(m0, 0.5 * (a + b), wa);
                mY.write(float4(o, 0, 0, 1), uint2(q));
                if (even) {
                    float4 mc = mC.read(uint2(q / 2));
                    mC.write(float4(mix(mc.rg, 0.5 * (ca + cb), wa), 0, 1), uint2(q / 2));
                }
            }
        } else {
            // Ghost: at the P marker position (within 3 pixels) but not at the C marker position → C, the other way
            // round → P. Only right around pixels that are cyan in M (1 pixel); replacing wider areas showed large
            // patches of background from another moment when the camera turned fast
            if (pass == 1 || p.mkGhost == 0) return;  // ghosts are erased in the first pass
            int2 qc = q - int2(m.dx, m.dy);
            bool inP = inMk(q, m) && anyBits(flags, q, 3, 24u, p);
            bool inC = inMk(qc, m) && anyBits(flags, clamp(qc, int2(0), lim), 3, 24u, p);
            if (inP == inC || !anyBits(flags, q, 1, 32u, p)) return;
            o = inP ? cY.read(uint2(q)).r : pY.read(uint2(q)).r;
            mY.write(float4(o, 0, 0, 1), uint2(q));
            if (even) mC.write(inP ? cC.read(uint2(q / 2)) : pC.read(uint2(q / 2)), uint2(q / 2));
        }
        if (abs(o - m0) * 255.0 > float(p.countMin)) atomic_fetch_add_explicit(&counters[5], 1u, memory_order_relaxed);
    }
    """
}
