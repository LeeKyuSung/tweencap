import CoreVideo
import Foundation
import Metal

/// GPU part of the per-pixel in-between frame repair (MidFixer `Method.pixel`). MidFixer first judges the frame pair on
/// the CPU (scene cut, whole-picture pan, subtitle change, moving text rows) and then calls this.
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
/// - Moving text rows (kTextMv): rows of text attached to objects that move across the screen (interaction prompts).
///   When the CPU has paired the text rows of the two frames and measured the shift, pixels around the row (at its P
///   and C positions) that the shift explains get no static or subtitle-change repair (kFlags), and at the halfway
///   position pixels where P moved halfway and C moved back halfway agree are drawn as their average (the background
///   where they disagree stays interpolated).
/// - Moving repeated patterns: static candidates whose in-between pixel is explained by another motion (across the
///   pattern's grain) are left out of the static pixels (railing bars or double road lines moving by one pattern period
///   matched in both real frames by chance; kRep turns kFlags bit 1 into 64).
/// - Top and bottom edge rows (kEdge*): Apple's low-latency interpolation spoils the top and bottom rows at heights that
///   are not a multiple of 16 (1080): near the edge its motion falls toward 0, so the real frames are mixed moved too
///   little, and where it read outside the picture as 0 the rows come out dark and green (the bottom two rows even
///   without motion). They are filled from the real frames, moved by the motion the engine drew in the intact bands of M
///   further in (compared per band on the same rows, fitted with a line that grows toward the edge, interpolated per
///   pixel). This runs whether or not the rest of the repair is on (runEdge).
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
        /// Top and bottom edge rows (kEdge*): on, and the settings run and runEdge fill in from EdgeOptions and the size
        /// (setupEdge; see the kEdge* shader comments). Segment width and count, wide-search range of the half motion
        /// (quarter-size pixels), band height and count (band starts in edgeBands), quarter-size rows read, rows read from
        /// the edge (K), bottom rows that always break, the most rows that can be filled
        public var useEdge: Int32 = 0, edgeSegW: Int32 = 128, edgeSegN: Int32 = 0
        public var edgeR4x: Int32 = 16, edgeR4y: Int32 = 16, edgeBandH: Int32 = 16, edgeNBand: Int32 = 0
        public var edgeH4: Int32 = 0, edgeK: Int32 = 0, edgeBot: Int32 = 2, edgeNMax: Int32 = 0
        /// Damage tail (times the half motion), small-motion bias, quarter-size moving-pixel threshold, static weight 1 and 0
        /// thresholds, static-source texture threshold, perspective slope limit and band distance for slopes, excess cap and
        /// trust threshold, share of moving pixels for a known band, rows over which a source ramps in at the edge
        public var edgeKT: Float = 1.5, edgeLambda: Float = 0.05, edgeTau4: Float = 2.5, edgeTau: Float = 3, edgeTauHi: Float = 6, edgeTex: Float = 16
        public var edgeGMax: Float = 0.25, edgeGSep: Float = 24, edgeCap: Float = 10, edgeSup: Float = 1, edgeMinFrac: Float = 0.25, edgeRamp: Float = 3
        /// Evidence against a move (shader eWst): the moved side disagreeing this many times (low to high) more than the
        /// in-place side moves the weight toward static
        public var edgeRatioLo: Float = 4, edgeRatioHi: Float = 6
        /// Threshold of the pull toward 0 (chroma) left by reading outside the picture
        public var edgeDetC: Float = 8
        /// Cells around a hypothesis, chroma rows the pull may skip, and the switches: perspective, median of three segments,
        /// pull detection, static-source check
        public var edgeTol4: Int32 = 1, edgeDetGap: Int32 = 6, edgePersp: Int32 = 1, edgeMed: Int32 = 1, edgeDet: Int32 = 1, edgeSrcChk: Int32 = 1
        /// Hypothesis choice: damage penalty, band-weighted mean, evidence from damaged bands
        public var edgeDam: Int32 = 1, edgeWMean: Int32 = 1, edgeTail: Int32 = 1
        /// Static weight: include the window outside the picture (edge row only), use evidence against the move
        public var edgeSOut: Int32 = 1, edgeRefute: Int32 = 1
        /// Row where the source weight ramp starts (the real frame's own last row is not used as a source), refutation verdicts weighted by
        /// source trust, refutation over a 3x3 window, source HUD check over 3x3, and keeping the engine's pixel when everything is refuted
        /// (EdgeOptions)
        public var edgeRampS: Float = 1
        public var edgeRefW: Int32 = 1, edgeRefWin: Int32 = 1, edgeHud3: Int32 = 1, edgeTailM: Int32 = 1
        /// Row and column steps of the refinement and column step of the coarse search (EdgeOptions)
        public var edgeFRowSt: Int32 = 2, edgeFColSt: Int32 = 2, edgeVColSt: Int32 = 2
        /// Size of the list of pixels to search for moving repeated patterns (run sets it)
        public var repCap: Int32 = 0
        public init() {}
    }

    /// A box that moves between the two frames (used for moving text rows): the box in P (x0..x1, y0..y1, including a
    /// margin), the shift from P to C (dx, dy), and the shift to the halfway position (ax, ay; the rest is on the C
    /// side). g = C luma / P luma (text fading in or out)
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
    /// Settings of the top and bottom edge row fill (MidFixer.Options.edge)
    public struct EdgeOptions: Sendable {
        /// Horizontal segment width (pixels, rounded up to a multiple of 8, 32 to 128). A motion line is fitted per
        /// segment, and per pixel the motion is interpolated linearly between segment centers
        public var segW = 128
        /// Range of the motion searched (P → C, pixels, up to 128): ±rangeX across, ±rangeY up and down. Searched at
        /// quarter size in steps of 8 pixels (4 pixels of half motion), then refined at full size by ±2 pixels of half
        /// motion in 0.5 steps
        public var rangeX = 128, rangeY = 128
        /// Damage tail = bandK times the half motion (2 more rows at the bottom). A band is compared for a motion only
        /// when it starts further in than that, and that many rows are filled. Where the engine's motion follows too
        /// little, the tail reaches about 1.5 times the half motion
        public var bandK: Float = 1.5
        /// Bias toward small motion: lambda is added to the per-pixel difference per pixel of half motion (|x|+|y|). On
        /// flat areas (black bars, white walls) every motion differs by less than 1 per pixel, and a large motion could
        /// win by chance
        public var lambda: Float = 0.05
        /// Perspective (a motion line through the bands that grows per row), median of three segments, filling as far as
        /// the trace of reading outside the picture as 0 goes (chroma pulled toward 0), and that trace's threshold
        public var perspective = true, median = true, detect = true
        public var detectPull: Float = 8
        /// Choosing the hypothesis. damage: when the bands a hypothesis calls damaged (start < 1.5|vertical half motion|
        /// + bottom rows) fit better (median of their lowest scores) than the intact bands fit the hypothesis (median of
        /// their scores there), the difference is added (up to the cap). With a real fast motion the damaged bands fit
        /// no motion well; a false hypothesis that one or two far bands match by chance is the reverse.
        /// weighted: each band's excess is averaged with the band's weight (mean of its wide-search scores - lowest, that
        /// is, how well it tells motions apart). Damaged bands score high for any motion, so their small excess would
        /// back a small hypothesis, and a clean far band's large objection would be cut by the cap and divided by the
        /// number of bands.
        /// tail: bands a hypothesis calls damaged are evidence against it too. The engine moves content too little in
        /// the tail (between 0 and the hypothesis), so a damaged band should match a motion in that range or nothing
        /// well. When its best score in that range is Params.edgeRatioLo to edgeRatioHi times its overall best score
        /// (at least edgeTau), the excess (up to the cap, times the band's weight) is divided by the intact bands'
        /// weight and added. Damaged bands never back a hypothesis (they are not in the divisor). Without it, near bands
        /// that matched a small motion almost exactly were set aside as damaged, and a large motion that far bands
        /// matched by chance won
        public var damage = true, weighted = true, tail = true
        /// Static weight. outWindow: the 3x3 windows around a pixel include the window outside the picture (edge row
        /// only). Every 3x3 window of the last row includes the next row, so a one-row static band (what is left of a
        /// letterbox bar while it shrinks) was pulled into motion by the next row, where the bar's border moves.
        /// refute: use evidence that the moved value is wrong. With two sources, their disagreement; with one, the
        /// position one more step along (P(x-2a) against C(x) in place, or the reverse). When the moved side disagrees
        /// Params.edgeRatioLo to edgeRatioHi times more than the in-place side, the pixel goes toward static. Rows at a
        /// band border have a P-C difference of about 4.5 from blur and were otherwise half mixed with the bright
        /// content above the band
        public var outWindow = true, refute = true
        /// Static-source check: a source position that is static but not explained by the motion (static texture, or
        /// different from the same frame one more step along: HUD, minimap) is not used (shader eWin)
        public var sourceCheck = true
        /// rampStart: the source weight ramp starts this many rows from the frame edge (at the source position). In captured real frames
        /// the last row is darker than the row inside it (about 5 on average, up to 20 in places); a source reading it refuted a correct
        /// moved value, and the fill fell back to an in-place value that happened to be dark in both frames. 1 leaves the last row out,
        /// 0 keeps the earlier behaviour.
        /// refuteWeighted: the verdict from the two moved sources disagreeing counts by the weaker source's weight; the rest comes from the
        /// stronger source's own check one step further along the motion.
        /// refuteWindow: refutation evidence is averaged over the 3x3 window centred on the pixel (single-pixel differences in textured
        /// areas jumped across the thresholds and left scattered light and dark specks). Taking the best window around the pixel instead
        /// brightened a one-row black bar at the edge, whose windows include the moving bright rows above it.
        /// hudWindow: a source counts as a static overlay (HUD) when any pixel within its 3x3 is static and textured. A single pixel just
        /// over the threshold carried a white HUD letter pixel onto a static background.
        /// keepEngine: in the tail rows (where the engine does not read outside the picture: from the edge's vertical half motion plus the
        /// bottom rows on, outside the rows with chroma pulled toward 0), when stillness, the moved value and both one-step checks are all
        /// refuted and the engine's pixel shows no trace of reading 0 outside the picture (luma or a chroma plane more than detectPull
        /// below every candidate), the engine's pixel is kept. Two layers moving differently inside one segment (a banner and a pillar in
        /// front of it) mixed two disagreeing sources into a grey patch, while the engine had drawn the pillar edge correctly. Applied to
        /// all fill rows, it brought back the engine's green rows in fast scenes.
        public var rampStart: Float = 1
        public var refuteWeighted = true, refuteWindow = true, hudWindow = true, keepEngine = true
        /// GPU time. The refinement (kEdgeFine), which samples 16 band rows at every second pixel for each of 81 candidates, was the
        /// heaviest part of the edge fill. fineRowStep: compare every this many band rows; fineColStep: of those pixels, every this many;
        /// volColStep: compare every this many quarter-size columns in the coarse search (kEdgeVol). With all three at 2 the edge fill
        /// takes about a third less GPU time on an M4 iMac, and on test footage the filled rows are as good as with 1 (green rows,
        /// stairs, black bars, specks). 1 gives the earlier result. Exact rewrites (counting rows shared by bands once, splitting a
        /// candidate's rows over more threads) were not faster
        public var fineRowStep = 2, fineColStep = 2, volColStep = 2
        public init() {}
    }
    /// Start (distance from the edge) and height of the compared bands
    static let edgeBands: [Int32] = [8, 16, 24, 32, 40, 48, 56, 64, 72, 80, 88, 100]
    static let edgeBandH = 16

    /// Does the interpolation spoil the top and bottom rows at this size: when the height is not a multiple of 16
    /// (1080 is spoiled, 720 is clean; the low-latency interpolation accepted only these two sizes when measured, so
    /// other sizes follow this rule, assuming the engine pads to a multiple of 16 inside)
    public static func edgeDefect(height: Int) -> Bool { height % 16 != 0 }
    /// Luma rows at the bottom that break even without motion (1080: the bottom two rows -18 and -12, the bottom chroma
    /// row 110/140 → 98/125)
    public static let edgeBotRows = 2

    /// Result of one edge segment (full size): half motion a at the edge row (half the P → C motion, from the segment
    /// line), the chosen hypothesis's score (infinite for an unknown segment), and the most rows filled in its columns
    public struct EdgeSegResult: Sendable {
        public var ax: Float, ay: Float, cost: Float, rows: Int
    }
    public static let maxTexts = 8

    /// Changed pixels (luma changed by more than countMin): the static, pan and change shares and the total
    public struct Counts {
        /// Top and bottom edge row fill: luma pixels changed, the most rows filled in the top and in the bottom band, and
        /// the per-segment results (top band segments, then bottom band)
        public var edge = 0, edgeTop = 0, edgeBot = 0
        public var edgeSegs: [EdgeSegResult] = []
        public var stat = 0, trans = 0, sw = 0, total = 0, big = 0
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
    private let textPS: MTLComputePipelineState
    private let edgeDownPS: MTLComputePipelineState
    private let edgeStatPS: MTLComputePipelineState
    private let edgeVolPS: MTLComputePipelineState
    private let edgeSelectPS: MTLComputePipelineState
    private let edgeFinePS: MTLComputePipelineState
    private let edgeLinePS: MTLComputePipelineState
    private let edgeMotionPS: MTLComputePipelineState
    private let edgeChromaPS: MTLComputePipelineState
    private let edgeExtPS: MTLComputePipelineState
    private let edgeRowsPS: MTLComputePipelineState
    private let edgeFillPS: MTLComputePipelineState
    private let repArgsPS: MTLComputePipelineState
    private let repPS: MTLComputePipelineState
    /// Moving repeated patterns: the list of pixels to search that kFlags gathers (x | y << 16), and the threadgroup
    /// count to run for it (indirect dispatch arguments)
    private var repList: MTLBuffer?
    private let repArgs: MTLBuffer
    private var cache: CVMetalTextureCache?
    private var flags: MTLTexture?
    private let counters: MTLBuffer
    /// Edge row fill: quarter-size luma of the top and bottom bands (P top, P bottom, C top, C bottom, M top, M bottom,
    /// edgeH4 rows each), P-C difference and texture ranges of the K edge rows (rgba16f: S, P range, C range), scores
    /// of all wide-search candidates (per edge, band and segment), band results (three float4 sets: best wide-search
    /// value, lowest score, refined value), trusted bands per segment (bits), segment lines and hypotheses (two float4,
    /// read by the CPU for reports), half motion per pixel (rg32f, edgeNMax rows per edge), chroma fill values and pull
    /// (rgba32f), pull rows per chroma column, rows to fill per luma column (read by the CPU for reports)
    private var edgeSmall: MTLTexture?
    private var edgeStat: MTLTexture?
    private var edgeHud: MTLTexture?
    private var edgeVol: MTLBuffer?
    private var edgeBand: MTLBuffer?
    private var edgeSel: MTLBuffer?
    private var edgeSeg: MTLBuffer?
    private var edgeMotion: MTLTexture?
    private var edgeChroma: MTLTexture?
    private var edgeExt: MTLBuffer?
    private var edgeRows: MTLBuffer?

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
            textPS = try make("kTextMv")
            edgeDownPS = try make("kEdgeDown")
            edgeStatPS = try make("kEdgeStat")
            edgeVolPS = try make("kEdgeVol")
            edgeSelectPS = try make("kEdgeSelect")
            edgeFinePS = try make("kEdgeFine")
            edgeLinePS = try make("kEdgeLine")
            edgeMotionPS = try make("kEdgeMotion")
            edgeChromaPS = try make("kEdgeChroma")
            edgeExtPS = try make("kEdgeExt")
            edgeRowsPS = try make("kEdgeRows")
            edgeFillPS = try make("kEdgeFill")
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

    /// Prepares the edge row fill: puts the settings and size into Params and makes the band, candidate and per-pixel
    /// buffers. false (no fill) at sizes the engine does not spoil (edgeDefect) or that are too small
    private func setupEdge(_ prm: inout Params, _ o: EdgeOptions, w: Int, h: Int) -> Bool {
        prm.useEdge = 0
        guard Self.edgeDefect(height: h), w >= 256 else { return false }
        // Threadgroup memory (kEdgeVol 36x64, kEdgeFine 16x64) limits the segment width to 128 and the half motion to 64
        // (16 quarter-size cells)
        let segW = min(128, max(32, (o.segW + 7) / 8 * 8))
        let r4x = min(16, max(1, o.rangeX / 8)), r4y = min(16, max(1, o.rangeY / 8))
        let bands = Self.edgeBands, bandH = Self.edgeBandH
        // Most rows that can be filled: the tail (bandK times the vertical half motion range) + bottom rows + 2 rows
        // (when the pull reaches further)
        let nm = Int((o.bandK * Float(4 * r4y)).rounded(.up)) + Self.edgeBotRows + 2
        // Rows read from the edge: the furthest band and the rows to fill, plus the half motion further in (multiple of 8)
        let k = (max(Int(bands.last ?? 0) + bandH + 4 * r4y + 4, nm + 4 * r4y + 4) + 7) / 8 * 8
        let segN = (w + segW - 1) / segW
        // kEdgeSelect puts band pairs on 16x16 threads and bands in the bits of an int
        guard 2 * k <= h, segN <= 64, bands.count <= 16 else { return false }
        prm.edgeSegW = Int32(segW)
        prm.edgeSegN = Int32(segN)
        prm.edgeR4x = Int32(r4x)
        prm.edgeR4y = Int32(r4y)
        prm.edgeBandH = Int32(bandH)
        prm.edgeNBand = Int32(bands.count)
        prm.edgeH4 = Int32(k / 4)
        prm.edgeK = Int32(k)
        prm.edgeBot = Int32(Self.edgeBotRows)
        prm.edgeNMax = Int32(nm)
        prm.edgeKT = o.bandK
        prm.edgeLambda = o.lambda
        prm.edgePersp = o.perspective ? 1 : 0
        prm.edgeMed = o.median ? 1 : 0
        prm.edgeDet = o.detect ? 1 : 0
        prm.edgeDetC = o.detectPull
        prm.edgeDam = o.damage ? 1 : 0
        prm.edgeWMean = o.weighted ? 1 : 0
        prm.edgeTail = o.tail ? 1 : 0
        prm.edgeSOut = o.outWindow ? 1 : 0
        prm.edgeRefute = o.refute ? 1 : 0
        prm.edgeSrcChk = o.sourceCheck ? 1 : 0
        prm.edgeRampS = o.rampStart
        prm.edgeRefW = o.refuteWeighted ? 1 : 0
        prm.edgeRefWin = o.refuteWindow ? 1 : 0
        prm.edgeHud3 = o.hudWindow ? 1 : 0
        prm.edgeTailM = o.keepEngine ? 1 : 0
        prm.edgeFRowSt = Int32(max(1, o.fineRowStep))
        prm.edgeFColSt = Int32(max(1, o.fineColStep))
        prm.edgeVColSt = Int32(max(1, o.volColStep))
        func tex(_ t: inout MTLTexture?, _ f: MTLPixelFormat, _ tw: Int, _ th: Int) -> Bool {
            if t?.width != tw || t?.height != th || t?.pixelFormat != f {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: tw, height: th, mipmapped: false)
                d.usage = [.shaderRead, .shaderWrite]
                d.storageMode = .private
                t = device.makeTexture(descriptor: d)
            }
            return t != nil
        }
        func buf(_ b: inout MTLBuffer?, _ len: Int, shared: Bool = false) -> Bool {
            if (b?.length ?? 0) < len { b = device.makeBuffer(length: len, options: shared ? .storageModeShared : .storageModePrivate) }
            return b != nil
        }
        let nAll = 2 * bands.count * segN
        let cand = (2 * r4y + 1) * (2 * r4x + 1)
        guard tex(&edgeSmall, .r32Float, w / 4, 6 * (k / 4)), tex(&edgeStat, .rgba16Float, w, 2 * k), tex(&edgeHud, .rg16Float, w, 2 * k),
              tex(&edgeMotion, .rg32Float, w, 2 * nm), tex(&edgeChroma, .rgba32Float, w / 2, 2 * (nm / 2)),
              buf(&edgeVol, nAll * cand * 4), buf(&edgeBand, 3 * nAll * 16), buf(&edgeSel, 2 * segN * 4),
              buf(&edgeSeg, 4 * segN * 16, shared: true), buf(&edgeExt, 2 * (w / 2) * 4), buf(&edgeRows, 4 * w * 4, shared: true)
        else { return false }
        prm.useEdge = 1
        return true
    }

    /// Encodes the edge row fill: quarter-size bands → P-C difference and texture ranges → wide search per band →
    /// hypothesis choice → refinement of the trusted bands → segment lines → half motion per pixel → chroma fill values
    /// and pull → pull rows → rows to fill → fill (see the kEdge* shader comments)
    private func encodeEdge(_ enc: MTLComputeCommandEncoder, _ prm: inout Params, pY: MTLTexture, pC: MTLTexture, cY: MTLTexture, cC: MTLTexture,
                            mY: MTLTexture, mC: MTLTexture) {
        guard prm.useEdge != 0, let small = edgeSmall, let stat = edgeStat, let hud = edgeHud, let vol = edgeVol, let band = edgeBand, let sel = edgeSel,
              let seg = edgeSeg, let motion = edgeMotion, let chroma = edgeChroma, let ext = edgeExt, let rows = edgeRows else { return }
        let segN = Int(prm.edgeSegN), nb = Int(prm.edgeNBand), w = Int(prm.w), k = Int(prm.edgeK), nm = Int(prm.edgeNMax)
        var bands = Self.edgeBands
        let t16 = MTLSize(width: 16, height: 16, depth: 1), t32 = MTLSize(width: 32, height: 1, depth: 1)
        func g16(_ x: Int, _ y: Int, _ z: Int) -> MTLSize { MTLSize(width: (x + 15) / 16, height: (y + 15) / 16, depth: z) }
        func g32(_ x: Int) -> MTLSize { MTLSize(width: (x + 31) / 32, height: 2, depth: 1) }
        enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBytes(&bands, length: bands.count * 4, index: 10)
        enc.setBuffer(counters, offset: 0, index: 1)
        enc.setBuffer(vol, offset: 0, index: 8)
        enc.setBuffer(band, offset: 0, index: 9)
        enc.setBuffer(sel, offset: 0, index: 11)
        enc.setBuffer(seg, offset: 0, index: 12)
        enc.setBuffer(ext, offset: 0, index: 13)
        enc.setBuffer(rows, offset: 0, index: 14)
        enc.setComputePipelineState(edgeDownPS)
        enc.setTextures([pY, cY, mY, small], range: 0..<4)
        enc.dispatchThreadgroups(g16(w / 4, Int(prm.edgeH4), 6), threadsPerThreadgroup: t16)
        enc.setComputePipelineState(edgeStatPS)
        enc.setTextures([pY, cY, stat, hud], range: 0..<4)
        enc.dispatchThreadgroups(g16(w, k, 2), threadsPerThreadgroup: t16)
        enc.setComputePipelineState(edgeVolPS)
        enc.setTexture(small, index: 0)
        enc.dispatchThreadgroups(MTLSize(width: segN, height: nb, depth: 2), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.setComputePipelineState(edgeSelectPS)
        enc.dispatchThreadgroups(MTLSize(width: segN, height: 2, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.setComputePipelineState(edgeFinePS)
        enc.setTextures([pY, cY, mY, stat], range: 0..<4)
        enc.dispatchThreadgroups(MTLSize(width: segN, height: nb, depth: 2), threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1))
        enc.setComputePipelineState(edgeLinePS)
        enc.dispatchThreadgroups(g32(segN), threadsPerThreadgroup: t32)
        enc.setComputePipelineState(edgeMotionPS)
        enc.setTexture(motion, index: 0)
        enc.dispatchThreadgroups(g16(w, nm, 2), threadsPerThreadgroup: t16)
        enc.setComputePipelineState(edgeChromaPS)
        enc.setTextures([pC, cC, mC, stat, motion, chroma, pY, cY, hud], range: 0..<9)
        enc.dispatchThreadgroups(g16(w / 2, nm / 2, 2), threadsPerThreadgroup: t16)
        enc.setComputePipelineState(edgeExtPS)
        enc.setTexture(chroma, index: 0)
        enc.dispatchThreadgroups(g32(w / 2), threadsPerThreadgroup: t32)
        enc.setComputePipelineState(edgeRowsPS)
        enc.setTexture(motion, index: 0)
        enc.dispatchThreadgroups(g32(w), threadsPerThreadgroup: t32)
        enc.setComputePipelineState(edgeFillPS)
        enc.setTextures([pY, cY, mY, mC, stat, motion, chroma, pC, cC, hud], range: 0..<10)
        enc.dispatchThreadgroups(g16(w, nm, 2), threadsPerThreadgroup: t16)
    }

    /// Reads the edge segment results of a finished command (for reports): half motion at the edge row, hypothesis score
    /// and the most rows filled in the segment's columns
    private func edgeResults(_ prm: Params, into c: inout Counts) {
        guard prm.useEdge != 0, let seg = edgeSeg, let rows = edgeRows else { return }
        let n = Int(prm.edgeSegN), w = Int(prm.w), sw = Int(prm.edgeSegW)
        let v = seg.contents().assumingMemoryBound(to: SIMD4<Float>.self)
        let r = rows.contents().assumingMemoryBound(to: Int32.self)
        c.edgeSegs = (0..<(2 * n)).map { i in
            let e = i / n, x0 = (i % n) * sw, x1 = min(w, x0 + sw)
            var most: Int32 = 0
            for x in x0..<x1 { most = max(most, r[e * w + x]) }
            let line = v[2 * i], info = v[2 * i + 1]
            return EdgeSegResult(ax: line.x, ay: line.y, cost: info.x > 0.5 ? info.y : .infinity, rows: Int(most))
        }
        c.edgeTop = c.edgeSegs.prefix(n).map(\.rows).max() ?? 0
        c.edgeBot = c.edgeSegs.suffix(n).map(\.rows).max() ?? 0
    }

    /// Fills only the top and bottom edge rows. The interpolation engine spoils them, so this is called even when the
    /// rest of the repair is off. 420v and 420f only. Empty Counts at sizes with nothing to fill, nil on failure (M is
    /// then unchanged)
    public func runEdge(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer, edge: EdgeOptions,
                        countMin: Int32 = Params().countMin) -> Counts? {
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m)
        var prm = Params()
        prm.w = Int32(w)
        prm.h = Int32(h)
        prm.kind = 0
        prm.countMin = countMin
        guard CVPixelBufferGetPlaneCount(m) == 2, setupEdge(&prm, edge, w: w, h: h) else { return Counts() }
        var keep: [CVMetalTexture] = []
        guard let pY = texture(p, plane: 0, format: .r8Unorm, write: false, keep: &keep),
              let cY = texture(c, plane: 0, format: .r8Unorm, write: false, keep: &keep),
              let mY = texture(m, plane: 0, format: .r8Unorm, write: true, keep: &keep),
              let pC = texture(p, plane: 1, format: .rg8Unorm, write: false, keep: &keep),
              let cC = texture(c, plane: 1, format: .rg8Unorm, write: false, keep: &keep),
              let mC = texture(m, plane: 1, format: .rg8Unorm, write: true, keep: &keep) else { return nil }
        memset(counters.contents(), 0, 64)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        encodeEdge(enc, &prm, pY: pY, pC: pC, cY: cY, cC: cC, mY: mY, mC: mC)
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(keep) {}
        keep.removeAll()
        if let cache { CVMetalTextureCacheFlush(cache, 0) }
        guard cb.status == .completed else { return nil }
        var out = Counts()
        out.edge = Int(counters.contents().assumingMemoryBound(to: UInt32.self)[9])
        out.kernelMS = (cb.gpuEndTime - cb.gpuStartTime) * 1000
        edgeResults(prm, into: &out)
        return out
    }

    /// Repairs M in place. Returns nil on failure (M is then unchanged). With edge, the top and bottom edge rows are
    /// filled first (the checks and repairs after that see the filled M)
    public func run(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer, params: Params,
                    beforePrevious pp: CVPixelBuffer? = nil, texts: [Marker] = [],
                    edge: EdgeOptions? = nil) -> Counts? {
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
        var txs = Array(texts.prefix(Self.maxTexts))
        if !yuv { txs.removeAll() }  // text rows are judged for 420v only (the CPU reads the chroma plane)
        prm.useTx = txs.isEmpty ? 0 : 1
        prm.txCount = Int32(txs.count)
        if txs.isEmpty { txs.append(Marker(x0: 0, y0: 0, x1: 0, y1: 0, dx: 0, dy: 0, ax: 0, ay: 0)) }
        // Top and bottom edge rows: 420v and 420f only (the chroma plane is filled too)
        if let edge, yuv { _ = setupEdge(&prm, edge, w: w, h: h) } else { prm.useEdge = 0 }
        memset(counters.contents(), 0, 64)
        guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        let tg = MTLSize(width: 16, height: 16, depth: 1)
        let grid = MTLSize(width: (w + 15) / 16, height: (h + 15) / 16, depth: 1)
        // First: fill the top and bottom edge rows the interpolation spoiled from the real frames (the checks and repairs
        // after this see the filled M)
        encodeEdge(enc, &prm, pY: pY, pC: pC, cY: cY, cC: cC, mY: mY, mC: mC)
        enc.setComputePipelineState(flagsPS)
        enc.setTextures([pY, pC, cY, cC, flags, ppY, mY], range: 0..<7)
        enc.setBytes(&prm, length: MemoryLayout<Params>.stride, index: 0)
        enc.setBuffer(counters, offset: 0, index: 1)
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
            // One grid per row, as large as its halfway box, z = row index (after the static and change repair)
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
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        withExtendedLifetime(keep) {}
        keep.removeAll()
        // Release the used texture wrappers from the cache right away too (so they do not pile up over hours)
        if let cache { CVMetalTextureCacheFlush(cache, 0) }
        guard cb.status == .completed else { return nil }
        let n = counters.contents().assumingMemoryBound(to: UInt32.self)
        var out = Counts(edge: Int(n[9]), stat: Int(n[0]), trans: Int(n[1]), sw: Int(n[2]), total: Int(n[3]), big: Int(n[4]), text: Int(n[6]),
                         repTried: Int(n[7]), repMoving: Int(n[8]), kernelMS: (cb.gpuEndTime - cb.gpuStartTime) * 1000)
        edgeResults(prm, into: &out)
        return out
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
        int useTx; int txCount;
        float txE0; float txE1;
        int txExplain;
        int txY; int txOutY;
        int consR; int consMin;
        int useEdge; int edgeSegW; int edgeSegN;
        int edgeR4x; int edgeR4y; int edgeBandH; int edgeNBand;
        int edgeH4; int edgeK; int edgeBot; int edgeNMax;
        float edgeKT; float edgeLambda; float edgeTau4; float edgeTau; float edgeTauHi; float edgeTex;
        float edgeGMax; float edgeGSep; float edgeCap; float edgeSup; float edgeMinFrac; float edgeRamp; float edgeRatioLo; float edgeRatioHi;
        float edgeDetC;
        int edgeTol4; int edgeDetGap; int edgePersp; int edgeMed; int edgeDet; int edgeSrcChk;
        int edgeDam; int edgeWMean; int edgeTail;
        int edgeSOut; int edgeRefute;
        float edgeRampS; int edgeRefW; int edgeRefWin; int edgeHud3; int edgeTailM; int edgeFRowSt; int edgeFColSt; int edgeVColSt;
        int repCap;
    };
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
                       constant Params& p [[buffer(0)]],
                       device atomic_uint* counters [[buffer(1)]],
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

    // Top and bottom edge rows. Apple's low-latency interpolation spoils the top and bottom rows at heights that are
    // not a multiple of 16 (1080). Measured with two frames of value noise moved by a known shift: with vertical
    // motion, both bands (the side content comes in from and the side it leaves through) are mixed with too little
    // motion in about |a.y| rows (a = half the shift; the engine's motion falls toward 0 near the edge, and a weaker
    // tail reaches about 1.5|a.y|), and where it read outside the picture as 0 they come out dark and green. The bottom
    // two rows are dark even without motion. 1280x720 and the left and right edges are clean. The in-between content of
    // those rows lies in P moved halfway (P(x-a)) or C moved back halfway (C(x+a)), whichever is inside the picture, so
    // it is filled from there (their mean when both are inside).
    //
    // The motion is measured in M itself (the motion the engine actually drew), in fixed bands 16 rows tall that start
    // 8 to 100 rows in from the edge:
    //  - kEdgeVol compares, for each band, every candidate motion under which that band is intact, all on the same rows
    //    (comparing each candidate on its own rows let small motions win on the rows nearest the edge, which follow too
    //    little).
    //  - kEdgeSelect takes each band's best motion as a hypothesis and keeps the one the bands fit best: the weighted
    //    mean of how much each band intact under the hypothesis scores near it above its own lowest score, plus a
    //    penalty when the bands it calls damaged fit better than the intact ones, plus evidence from damaged bands that
    //    match a motion outside the tail (0 to the hypothesis). One band that follows too little, or a chance match on
    //    a repeated pattern (a crosswalk), does not win this way.
    //  - kEdgeFine refines the bands that agree with it at full size, and kEdgeLine fits a line through them that grows
    //    per row (perspective: ground near the edge moves faster than further in).
    //  - kEdgeMotion interpolates the motion per pixel linearly between segment centers, and kEdgeRows sets the rows to
    //    fill per column (1.5 x the vertical half motion at the edge plus the bottom rows, or as far as the chroma
    //    shows the pull toward 0 left by reading outside the picture, kEdgeExt), so the filled rows do not step at
    //    segment borders.
    //  - kEdgeFill blends, per pixel, the moved values with the in-place mean of P and C by how static the pixel is,
    //    and takes no moved value from a source that is static but not explained by the motion (HUD, minimap).

    #define EBIG 1e30f
    // 8-bit values are read back as the exact integers: textures read them as k/255, and multiplying by 255 can be
    // slightly off k, so a luma difference exactly at a threshold could go the other way. All edge math uses integer
    // luma
    inline float eQ(float v) { return rint(255.0 * v); }
    inline float2 eQ2(float2 v) { return rint(255.0 * v); }
    // Row (luma or chroma) at distance d from the edge: d in the top band (e = 0), h-1-d in the bottom band (e = 1)
    inline int eRow(int d, int e, constant Params& p) { return e == 0 ? d : p.h - 1 - d; }
    inline float eRowF(float d, int e, constant Params& p) { return e == 0 ? d : float(p.h - 1) - d; }
    inline int eRowC(int d, int e, constant Params& p) { return e == 0 ? d : p.h / 2 - 1 - d; }
    inline int eBot(int e, constant Params& p) { return e == 1 ? p.edgeBot : 0; }
    // Largest vertical half motion under which a band starting at b is intact: (b - bottom rows) / tail factor, at most
    // the search range
    inline float eDMax(int b, int e, constant Params& p) { return min(float(4 * p.edgeR4y), float(b - eBot(e, p)) / p.edgeKT); }

    // Bilinear luma (0 to 255) at edge coordinates (x, d). x is clamped to [0, w-1] and d to [0, K-1], neighbours too
    inline float eYbil(texture2d<float, access::read> t, float x, float d, int e, constant Params& p) {
        x = clamp(x, 0.0, float(p.w - 1));
        d = clamp(d, 0.0, float(p.edgeK - 1));
        int x0 = int(floor(x)), d0 = int(floor(d));
        int x1 = min(x0 + 1, p.w - 1), d1 = min(d0 + 1, p.edgeK - 1);
        float u = x - float(x0), v = d - float(d0);
        int y0 = eRow(d0, e, p), y1 = eRow(d1, e, p);
        float a = eQ(t.read(uint2(x0, y0)).r), b = eQ(t.read(uint2(x1, y0)).r), c = eQ(t.read(uint2(x0, y1)).r), q = eQ(t.read(uint2(x1, y1)).r);
        return mix(mix(a, b, u), mix(c, q, u), v);
    }
    // Bilinear Cb and Cr (0 to 255) of the half-size chroma plane at edge coordinates. d is clamped to [0, K/2-1]
    inline float2 eCbil(texture2d<float, access::read> t, float x, float d, int e, constant Params& p) {
        int cw = p.w / 2, kc = p.edgeK / 2;
        x = clamp(x, 0.0, float(cw - 1));
        d = clamp(d, 0.0, float(kc - 1));
        int x0 = int(floor(x)), d0 = int(floor(d));
        int x1 = min(x0 + 1, cw - 1), d1 = min(d0 + 1, kc - 1);
        float u = x - float(x0), v = d - float(d0);
        int y0 = eRowC(d0, e, p), y1 = eRowC(d1, e, p);
        float2 a = eQ2(t.read(uint2(x0, y0)).rg), b = eQ2(t.read(uint2(x1, y0)).rg), c = eQ2(t.read(uint2(x0, y1)).rg), q = eQ2(t.read(uint2(x1, y1)).rg);
        return mix(mix(a, b, u), mix(c, q, u), v);
    }
    // Like eYbil, but d is only clamped to the picture height (reads more than K rows in from the edge)
    inline float eYbilH(texture2d<float, access::read> t, float x, float d, int e, constant Params& p) {
        x = clamp(x, 0.0, float(p.w - 1));
        d = clamp(d, 0.0, float(p.h - 1));
        int x0 = int(floor(x)), d0 = int(floor(d));
        int x1 = min(x0 + 1, p.w - 1), d1 = min(d0 + 1, p.h - 1);
        float u = x - float(x0), v = d - float(d0);
        int y0 = eRow(d0, e, p), y1 = eRow(d1, e, p);
        float a = eQ(t.read(uint2(x0, y0)).r), b = eQ(t.read(uint2(x1, y0)).r), c = eQ(t.read(uint2(x0, y1)).r), q = eQ(t.read(uint2(x1, y1)).r);
        return mix(mix(a, b, u), mix(c, q, u), v);
    }
    // Source weight: 1 if the source position (xx, dd) is inside the picture (ramping from 0 to 1 over edgeRamp rows that start edgeRampS rows
    // from the edge, so the real frame's own last row is not used as a source), 0 if that position is static but not explained by the motion.
    // Static is judged, as for the pixel being filled, by the 3x3 window containing it with the smallest P-C difference (kEdgeStat writes that
    // minimum to hud.g; a window straddling the border of a moving background would call a HUD outline moving). Not explained: a static
    // textured pixel within its 3x3 (hud.r, edgeHud3; with that off, the frame's 3x3 luma range at the position above edgeTex: HUD and minimap
    // text) or, with mc, a difference of more than edgeTex from the same frame one more step along (position + s2: -2a in P, +2a in C; a moving
    // flat area must look the same there for a static look to make sense). k = 0 for P, 1 for C
    inline float eWin(texture2d<float, access::read> st, texture2d<float, access::read> hud, texture2d<float, access::read> img,
                      float xx, float dd, int k, int e, float2 s2, bool mc, constant Params& p) {
        // The ramp starts edgeRampS rows from the edge (0 gives the earlier ramp)
        float win = clamp((dd + 0.5 - p.edgeRampS) / p.edgeRamp, 0.0, 1.0) * ((xx >= 0.0 && xx <= float(p.w - 1)) ? 1.0 : 0.0);
        if (p.edgeSrcChk != 0 && win > 0.0) {
            int xi = int(rint(clamp(xx, 0.0, float(p.w - 1)))), di = int(rint(clamp(dd, 0.0, float(p.edgeK - 1))));
            // Static overlay (HUD) within the 3x3 around the position (hud.r) and the smallest S over the 3x3 windows containing it (hud.g)
            float2 hv = hud.read(uint2(xi, e * p.edgeK + di)).rg;
            if (p.edgeHud3 != 0 && (uint(hv.x) & (k == 0 ? 1u : 2u)) != 0) return 0.0;
            float smin = hv.y;
            if (smin <= p.edgeTau) {
                float4 v = st.read(uint2(xi, e * p.edgeK + di));
                if (p.edgeHud3 == 0 && (k == 0 ? v.y : v.z) > p.edgeTex) return 0.0;
                float x2 = xx + s2.x, d2 = dd + s2.y;
                if (mc && x2 >= 0.0 && x2 <= float(p.w - 1) && d2 >= 0.0 && d2 <= float(p.h - 1) &&
                    abs(eYbil(img, xx, dd, e, p) - eYbilH(img, x2, d2, e, p)) > p.edgeTex) return 0.0;
            }
        }
        return win;
    }
    // Static weight of pixel x, d rows from the edge, from the 3x3 window containing it with the smallest P-C difference (S, 3x3 mean), so a
    // static pixel next to a changed border is not pulled into motion by a window that straddles the border. A textured pixel (3x3 luma range
    // above edgeTex in both frames: HUD and subtitle letters) is static on that alone. A flat pixel matches in place by chance easily (the same
    // ground colour on a fast-moving map), so it is static only when the two moved sources disagree (dv = |P(x-a) - C(x+a)| above edgeTau) or
    // there is only one source. The row at the edge also has a window half outside the picture (edgeSOut). Where the moved value can be
    // checked (ver, dv from eWstAt), the moved side disagreeing edgeRatioLo to edgeRatioHi times more than the in-place side (smin, at least
    // edgeTau) moves the weight toward static, for textured pixels too (edgeRefute: rows at a band border, whose 3x3 range includes the bright
    // row next to them). hold gives the static weight of a textured pixel
    inline float eSmin(texture2d<float, access::read> st, int x, int d, int e, constant Params& p) {
        float smin = EBIG;
        for (int j = -1; j <= 1; j++)
            for (int i = -1; i <= 1; i++) {
                int dj = d + j;
                float4 v = st.read(uint2(clamp(x + i, 0, p.w - 1), e * p.edgeK + clamp(dj, 0, p.edgeK - 1)));
                smin = min(smin, (dj < 0 && p.edgeSOut != 0) ? v.w : v.x);
            }
        return smin;
    }
    inline float eWst(texture2d<float, access::read> st, int x, int d, int e, bool ver, float dv, bool hold, constant Params& p) {
        float smin = eSmin(st, x, d, e, p);
        float r = p.edgeTauHi - p.edgeTau;
        float w0 = clamp((p.edgeTauHi - smin) / r, 0.0, 1.0);
        if (!ver) return w0;
        float4 s0 = st.read(uint2(x, e * p.edgeK + d));
        bool tex = (s0.y > p.edgeTex && s0.z > p.edgeTex) || hold;
        float g = clamp((dv - p.edgeTau) / r, 0.0, 1.0);
        if (p.edgeRefute == 0) return tex ? w0 : w0 * g;
        float cmp = clamp((dv / max(smin, p.edgeTau) - p.edgeRatioLo) / (p.edgeRatioHi - p.edgeRatioLo), 0.0, 1.0);
        return max(tex ? w0 : g * w0, g * cmp);
    }
    // Check of the moved value (when edgeRefW is off): with both sources, against each other (|P(x-a) - C(x+a)|); with only P, P one more step
    // along (P(x-2a)) against C in place; with only C, C(x+2a) against P in place. If that position is outside the picture (or static texture),
    // there is no check and the static weight alone decides (eWst). Sources agreeing with each other only confirm the moving content, not that
    // this pixel shows it: the moved value is used only when this pixel's look in P and C is explained by the motion (P(x) and P(x-2a), or C(x)
    // and C(x+2a), within edgeTex, with that position inside the picture and not static texture). Otherwise it may be covered (HUD) and keeps
    // the static weight (hold)
    inline float eWstAt(texture2d<float, access::read> st, texture2d<float, access::read> hud, texture2d<float, access::read> pY,
                        texture2d<float, access::read> cY, int x, int d, int e, float2 a, float wP, float wC, constant Params& p) {
        bool ver = false, hold = false;
        float dv = 0.0;
        float2 n2 = float2(0.0);
        if (wP > 0.0 && wC > 0.0) {
            ver = true;
            dv = abs(eYbil(pY, float(x) - a.x, float(d) - a.y, e, p) - eYbil(cY, float(x) + a.x, float(d) + a.y, e, p));
            if (p.edgeRefute != 0) {
                float xa = float(x) - 2.0 * a.x, da = float(d) - 2.0 * a.y, xb = float(x) + 2.0 * a.x, db = float(d) + 2.0 * a.y;
                bool expl = eWin(st, hud, pY, xa, da, 0, e, n2, false, p) > 0.0 &&
                            abs(eYbil(pY, float(x), float(d), e, p) - eYbil(pY, xa, da, e, p)) <= p.edgeTex;
                if (!expl)
                    expl = eWin(st, hud, cY, xb, db, 1, e, n2, false, p) > 0.0 &&
                           abs(eYbil(cY, float(x), float(d), e, p) - eYbil(cY, xb, db, e, p)) <= p.edgeTex;
                hold = !expl;
            }
        } else if (p.edgeRefute != 0 && wP > 0.0) {
            float x2 = float(x) - 2.0 * a.x, d2 = float(d) - 2.0 * a.y;
            if (eWin(st, hud, pY, x2, d2, 0, e, n2, false, p) > 0.0) { ver = true; dv = abs(eYbil(cY, float(x), float(d), e, p) - eYbil(pY, x2, d2, e, p)); }
        } else if (p.edgeRefute != 0 && wC > 0.0) {
            float x2 = float(x) + 2.0 * a.x, d2 = float(d) + 2.0 * a.y;
            if (eWin(st, hud, cY, x2, d2, 1, e, n2, false, p) > 0.0) { ver = true; dv = abs(eYbil(pY, float(x), float(d), e, p) - eYbil(cY, x2, d2, e, p)); }
        }
        return eWst(st, x, d, e, ver, dv, hold, p);
    }
    // Evidence for checking the moved value at one pixel: source weights wP, wC and moved values vP, vC, the one-step checks (P side
    // |C(x) - P(x-2a)|, C side |P(x) - C(x+2a)|) and whether those positions can be used, and whether the pixel's look in P and C is explained
    // by the motion (expl in eWstAt)
    struct EEv { float wP; float wC; float vP; float vC; float d1P; float d1C; uint fl; };
    #define EV_BOTH 1u
    #define EV_P2 2u
    #define EV_C2 4u
    #define EV_EXPL 8u
    #define EV_D1 16u
    inline EEv eEvid(texture2d<float, access::read> st, texture2d<float, access::read> hud, texture2d<float, access::read> pY,
                     texture2d<float, access::read> cY, int x, int d, int e, float2 a, constant Params& p) {
        EEv v;
        float2 n2 = float2(0.0);
        float xp = float(x) - a.x, dp = float(d) - a.y, xq = float(x) + a.x, dq = float(d) + a.y;
        v.wP = eWin(st, hud, pY, xp, dp, 0, e, -2.0 * a, true, p);
        v.wC = eWin(st, hud, cY, xq, dq, 1, e, 2.0 * a, true, p);
        v.vP = eYbil(pY, xp, dp, e, p);
        v.vC = eYbil(cY, xq, dq, e, p);
        float pq = eYbil(pY, float(x), float(d), e, p), cq = eYbil(cY, float(x), float(d), e, p);
        float x2 = float(x) - 2.0 * a.x, d2 = float(d) - 2.0 * a.y, x3 = float(x) + 2.0 * a.x, d3 = float(d) + 2.0 * a.y;
        bool okP2 = eWin(st, hud, pY, x2, d2, 0, e, n2, false, p) > 0.0, okC2 = eWin(st, hud, cY, x3, d3, 1, e, n2, false, p) > 0.0;
        float vP2 = eYbil(pY, x2, d2, e, p), vC2 = eYbil(cY, x3, d3, e, p);
        v.d1P = abs(cq - vP2);
        v.d1C = abs(pq - vC2);
        bool sP = v.wP >= v.wC;
        bool ok1 = sP ? okP2 : okC2, strong = sP ? v.wP > 0.0 : v.wC > 0.0;
        v.fl = (v.wP > 0.0 && v.wC > 0.0 ? EV_BOTH : 0u) | (okP2 ? EV_P2 : 0u) | (okC2 ? EV_C2 : 0u) |
               ((okP2 && abs(pq - vP2) <= p.edgeTex) || (okC2 && abs(cq - vC2) <= p.edgeTex) ? EV_EXPL : 0u) | (strong && ok1 ? EV_D1 : 0u);
        return v;
    }
    // Verdicts: g goes from 0 to 1 as the disagreement x goes from edgeTau to edgeTauHi; c goes from 0 to 1 as x goes from edgeRatioLo to
    // edgeRatioHi times the in-place disagreement smin (at least edgeTau)
    inline float2 eVerdict(float x, float smin, constant Params& p) {
        return float2(clamp((x - p.edgeTau) / (p.edgeTauHi - p.edgeTau), 0.0, 1.0),
                      clamp((x / max(smin, p.edgeTau) - p.edgeRatioLo) / (p.edgeRatioHi - p.edgeRatioLo), 0.0, 1.0));
    }
    // Static weight with refutation verdicts weighted by source trust (edgeRefW): the verdict on the two sources disagreeing (pairX) counts by
    // the weaker source's weight, the rest is the stronger source's one-step check (d1X); otherwise the rules of eWst. A source reading the
    // frame's last rows (weight 0.1 to 0.6) refuted a correct moved value and the fill fell back to an in-place value that happened to be dark
    // in both frames. w0, g and ver feed kEdgeFill's choice to keep the engine's pixel
    inline float eWstV(texture2d<float, access::read> st, int x, int d, int e, EEv v, float pairX, float d1X,
                       thread float& w0, thread float& g, thread bool& ver, constant Params& p) {
        float smin = eSmin(st, x, d, e, p);
        w0 = clamp((p.edgeTauHi - smin) / (p.edgeTauHi - p.edgeTau), 0.0, 1.0);
        bool both = (v.fl & EV_BOTH) != 0, d1ok = (v.fl & EV_D1) != 0;
        ver = both || d1ok;
        g = 0.0;
        if (!ver) return w0;
        float fw = (both && d1ok) ? min(v.wP, v.wC) : (both ? 1.0 : 0.0);
        float2 A = eVerdict(pairX, smin, p), B = eVerdict(d1X, smin, p);
        g = fw * A.x + (1.0 - fw) * B.x;
        float cmp = fw * A.y + (1.0 - fw) * B.y;
        float4 s0 = st.read(uint2(x, e * p.edgeK + d));
        bool tex = (s0.y > p.edgeTex && s0.z > p.edgeTex) || (both && (v.fl & EV_EXPL) == 0);
        return max(tex ? w0 : g * w0, g * cmp);
    }
    inline float eMed3(float a, float b, float c) { return max(min(a, b), min(max(a, b), c)); }
    // Median (mean of the middle two for an even count, as numpy.median). Sorts a
    inline float eMedian(thread float* a, int n) {
        for (int i = 1; i < n; i++) {
            float v = a[i];
            int j = i - 1;
            while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
            a[j + 1] = v;
        }
        return (n & 1) ? a[n / 2] : 0.5 * (a[n / 2 - 1] + a[n / 2]);
    }

    // Quarter-size bands: 4x4 mean luma. Rows count from the edge (y in the top band, h-1-y in the bottom). Slice k =
    // frame (0 P, 1 C, 2 M) * 2 + band
    kernel void kEdgeDown(texture2d<float, access::read> pY [[texture(0)]],
                          texture2d<float, access::read> cY [[texture(1)]],
                          texture2d<float, access::read> mY [[texture(2)]],
                          texture2d<float, access::write> sm [[texture(3)]],
                          constant Params& p [[buffer(0)]],
                          uint3 gid [[thread_position_in_grid]]) {
        int x4 = int(gid.x), r4 = int(gid.y), k = int(gid.z);
        if (x4 >= p.w / 4 || r4 >= p.edgeH4 || k >= 6) return;
        int f = k / 2, e = k % 2;
        float s = 0;
        for (int j = 0; j < 4; j++) {
            int y = eRow(4 * r4 + j, e, p);
            for (int i = 0; i < 4; i++) {
                int x = 4 * x4 + i;
                uint2 q = uint2(clamp(x, 0, p.w - 1), clamp(y, 0, p.h - 1));
                s += eQ(f == 0 ? pY.read(q).r : (f == 1 ? cY.read(q).r : mY.read(q).r));
            }
        }
        sm.write(float4(s / 16.0, 0, 0, 0), uint2(x4, k * p.edgeH4 + r4));
    }

    // For every pixel of the K edge rows: the 3x3 mean P-C difference at the same position (S, for the static test and weight) and the 3x3
    // luma range of P and of C (static-source test). Each 16x16 threadgroup reads the integer luma of its area once into threadgroup memory.
    // The same threadgroup writes the source HUD map (hud): r = whether a static (smallest S over the 3x3 windows containing it within
    // edgeTau) textured (3x3 luma range above edgeTex) pixel lies within the 3x3 around the pixel (bit 1 textured in P, 2 in C), g = the
    // smallest S over the 3x3 windows containing the pixel. eWin uses it to reject sources (edgeHud3) and reads S that way once instead of
    // nine times. A single-pixel HUD test let a HUD letter pixel just over the threshold through, and it was carried onto a static background
    // as a white dot. Threadgroup memory covers 3 pixels around the tile (22x22) to compute S 2 pixels around it (the half-precision value
    // written to st, at positions clamped to edge rows [0, K-1] and columns [0, w-1])
    kernel void kEdgeStat(texture2d<float, access::read> pY [[texture(0)]],
                          texture2d<float, access::read> cY [[texture(1)]],
                          texture2d<float, access::write> st [[texture(2)]],
                          texture2d<float, access::write> hud [[texture(3)]],
                          constant Params& p [[buffer(0)]],
                          uint3 gid [[thread_position_in_grid]],
                          uint3 tgp [[threadgroup_position_in_grid]],
                          uint3 lid [[thread_position_in_threadgroup]]) {
        threadgroup float tA[22][22], tB[22][22];
        threadgroup float tS[20][20];
        threadgroup uchar tT[20][20];
        threadgroup uchar tH[18][18];
        threadgroup float tM[18][18];
        int e = int(tgp.z), K = p.edgeK;
        int xs = int(tgp.x) * 16, ds = int(tgp.y) * 16, x0 = xs - 3, d0 = ds - 3;
        int li = int(lid.y * 16 + lid.x);
        for (int i = li; i < 22 * 22; i += 256) {
            int r = i / 22, c = i % 22;
            uint2 q = uint2(clamp(x0 + c, 0, p.w - 1), clamp(eRow(d0 + r, e, p), 0, p.h - 1));
            tA[r][c] = eQ(pY.read(q).r);
            tB[r][c] = eQ(cY.read(q).r);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int i = li; i < 400; i += 256) {
            int r = i / 20, c = i % 20;
            int xc = clamp(xs - 2 + c, 0, p.w - 1) - x0, dc = clamp(ds - 2 + r, 0, K - 1) - d0;
            float s = 0, pmx = 0, pmn = 255, cmx = 0, cmn = 255;
            for (int j = -1; j <= 1; j++)
                for (int k = -1; k <= 1; k++) {
                    float a = tA[dc + j][xc + k], b = tB[dc + j][xc + k];
                    s += abs(a - b);
                    pmx = max(pmx, a); pmn = min(pmn, a);
                    cmx = max(cmx, b); cmn = min(cmn, b);
                }
            tS[r][c] = float(half(s / 9.0));
            tT[r][c] = uchar((pmx - pmn > p.edgeTex ? 1u : 0u) | (cmx - cmn > p.edgeTex ? 2u : 0u));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (int i = li; i < 324; i += 256) {
            int r = i / 18, c = i % 18;
            int xn = clamp(xs - 1 + c, 0, p.w - 1), dn = clamp(ds - 1 + r, 0, K - 1);
            float smin = EBIG;
            for (int j = -1; j <= 1; j++)
                for (int k = -1; k <= 1; k++)
                    smin = min(smin, tS[clamp(dn + j, 0, K - 1) - (ds - 2)][clamp(xn + k, 0, p.w - 1) - (xs - 2)]);
            tH[r][c] = smin <= p.edgeTau ? tT[dn - (ds - 2)][xn - (xs - 2)] : uchar(0);
            tM[r][c] = smin;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int x = int(gid.x), d = int(gid.y);
        if (x >= p.w || d >= K || e > 1) return;
        int lx = int(lid.x) + 3, ly = int(lid.y) + 3;
        float s = 0, pmx = 0, pmn = 255, cmx = 0, cmn = 255;
        for (int j = -1; j <= 1; j++)
            for (int i = -1; i <= 1; i++) {
                float a = tA[ly + j][lx + i], b = tB[ly + j][lx + i];
                s += abs(a - b);
                pmx = max(pmx, a); pmn = min(pmn, a);
                cmx = max(cmx, b); cmn = min(cmn, b);
            }
        // The row at the edge (d = 0) also stores the P-C difference of the window half outside the picture (eWst)
        float so = 0;
        if (d == 0) {
            for (int i = -1; i <= 1; i++) so += abs(tA[ly][lx + i] - tB[ly][lx + i]);
            so /= 3.0;
        }
        st.write(float4(s / 9.0, pmx - pmn, cmx - cmn, so), uint2(x, e * K + d));
        uint bits = 0;
        for (int j = -1; j <= 1; j++)
            for (int k = -1; k <= 1; k++)
                bits |= uint(tH[clamp(d + j, 0, K - 1) - (ds - 1)][clamp(x + k, 0, p.w - 1) - (xs - 1)]);
        hud.write(float4(float(bits), tM[d - (ds - 1)][x - (xs - 1)], 0, 0), uint2(x, e * K + d));
    }

    // Wide search at quarter size (one threadgroup = one segment, one band, one edge): in band b (edgeBandH rows from b
    // rows in), every candidate under which the band is intact (vertical half motion at most eDMax) is compared on the
    // same rows. Only moving pixels (quarter-size P-C difference above edgeTau4) count: the per-pixel sum of the luma
    // differences between M and P(x-a) and between M and C(x+a). A candidate that compares less than half of the moving
    // pixels is dropped (EBIG). Output: the score of every candidate (vol, for kEdgeSelect), the band result (best
    // candidate with the small-motion bias added; ties go to the lower index, vertical first), the lowest score, and
    // the share of moving pixels
    #define EV_ROWS 36
    #define EV_COLS 64
    kernel void kEdgeVol(texture2d<float, access::read> sm [[texture(0)]],
                         constant Params& p [[buffer(0)]],
                         device float* vol [[buffer(8)]],
                         device float4* band [[buffer(9)]],
                         constant int* bands [[buffer(10)]],
                         uint3 tg [[threadgroup_position_in_grid]],
                         uint li [[thread_index_in_threadgroup]]) {
        // Quarter-size luma is a multiple of 1/16 (kEdgeDown), so 16 times it is an exact integer (half the threadgroup memory, so more
        // threadgroups fit on a core; 0xFFFF outside the picture)
        threadgroup ushort tP[EV_ROWS][EV_COLS];
        threadgroup ushort tC[EV_ROWS][EV_COLS];
        threadgroup float tM[4][32];
        threadgroup uchar tMv[4][32];
        threadgroup float rc[256];
        threadgroup int ri[256];
        threadgroup float rm[256];
        threadgroup float rs[256];
        threadgroup int rn[256];
        int s = int(tg.x), bi = int(tg.y), e = int(tg.z);
        int w4 = p.w / 4, sw4 = p.edgeSegW / 4, RX = p.edgeR4x, RD = p.edgeR4y, nr = p.edgeBandH / 4;
        int x0 = s * sw4, nx = min(sw4, w4 - x0);
        int b = bands[bi], r0 = b / 4;
        int dlim = int(floor(eDMax(b, e, p) / 4.0 + 1e-6));
        int rows = nr + 2 * dlim, cols = nx + 2 * RX;
        int oP = e * p.edgeH4, oC = (2 + e) * p.edgeH4, oM = (4 + e) * p.edgeH4;
        // Pixels outside the picture (horizontally) are -1 (luma is never negative)
        for (int i = int(li); i < rows * cols; i += 256) {
            int r = i / cols, c = i % cols;
            int x = x0 - RX + c, rr = r0 - dlim + r;
            bool in = x >= 0 && x < w4;
            tP[r][c] = in ? ushort(rint(16.0 * sm.read(uint2(x, oP + rr)).r)) : ushort(0xFFFF);
            tC[r][c] = in ? ushort(rint(16.0 * sm.read(uint2(x, oC + rr)).r)) : ushort(0xFFFF);
        }
        for (int i = int(li); i < nr * nx; i += 256) {
            int r = i / nx, c = i % nx;
            float a = sm.read(uint2(x0 + c, oP + r0 + r)).r, q = sm.read(uint2(x0 + c, oC + r0 + r)).r;
            tM[r][c] = sm.read(uint2(x0 + c, oM + r0 + r)).r;
            tMv[r][c] = abs(a - q) > p.edgeTau4 ? 1 : 0;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // Columns every edgeVColSt (the moving pixel count and fraction too)
        int vst = p.edgeVColSt, nmov = 0;
        for (int r = 0; r < nr; r++)
            for (int c = 0; c < nx; c += vst) nmov += tMv[r][c];
        int nxc = 2 * RX + 1, nc = (2 * RD + 1) * nxc;
        int idx = (e * p.edgeNBand + bi) * p.edgeSegN + s;
        device float* v = vol + idx * nc;
        // Each thread counts candidates i = li + 256k (k < 5, up to 33x33 = 1089) together, reading M and the moving
        // flag once per pixel and keeping one sum per candidate. Quarter-size luma values are multiples of 1/16, so the
        // sums do not depend on the order of addition. Scores are written, and the best is chosen, in increasing i
        float csum[5];
        int ccnt[5], cad[5], cax[5];
        bool cok[5];
        bool act = false;
        for (int k = 0; k < 5; k++) {
            int i = int(li) + 256 * k;
            cad[k] = i / nxc - RD;
            cax[k] = i % nxc - RX;
            cok[k] = i < nc && abs(cad[k]) <= dlim;
            act = act || cok[k];
            csum[k] = 0;
            ccnt[k] = 0;
        }
        if (act) {
            for (int r = 0; r < nr; r++)
                for (int c = 0; c < nx; c += vst) {
                    if (tMv[r][c] == 0) continue;
                    float m = tM[r][c];
                    for (int k = 0; k < 5; k++) {
                        if (!cok[k]) continue;
                        ushort ua = tP[r + dlim - cad[k]][c + RX - cax[k]], uq = tC[r + dlim + cad[k]][c + RX + cax[k]];
                        if (ua == 0xFFFF || uq == 0xFFFF) continue;
                        float a = float(ua) * 0.0625, q = float(uq) * 0.0625;
                        csum[k] += abs(m - a) + abs(m - q);
                        ccnt[k]++;
                    }
                }
        }
        float best = 2.0 * EBIG, mn = 2.0 * EBIG, sum1 = 0.0;
        int bix = -1, n1 = 0;
        for (int k = 0; k < 5; k++) {
            int i = int(li) + 256 * k;
            if (i >= nc) break;
            int ad4 = cad[k], ax4 = cax[k];
            float raw = EBIG;
            if (cok[k] && ccnt[k] > 0 && 2 * ccnt[k] >= nmov) raw = csum[k] / float(ccnt[k]);
            v[i] = raw;
            mn = min(mn, raw);
            if (raw < EBIG) {
                float cost = raw + p.edgeLambda * 4.0 * float(abs(ax4) + abs(ad4));
                if (cost < best) { best = cost; bix = i; }
                sum1 += raw;
                n1++;
            }
        }
        rc[li] = best; ri[li] = bix; rm[li] = mn; rs[li] = sum1; rn[li] = n1;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint st = 128; st > 0; st >>= 1) {
            if (li < st) {
                float c2 = rc[li + st];
                int i2 = ri[li + st];
                if (i2 >= 0 && (ri[li] < 0 || c2 < rc[li] || (c2 == rc[li] && i2 < ri[li]))) { rc[li] = c2; ri[li] = i2; }
                rm[li] = min(rm[li], rm[li + st]);
                rs[li] += rs[li + st];
                rn[li] += rn[li + st];
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (li == 0) {
            int i = ri[0];
            int nAll = 2 * p.edgeNBand * p.edgeSegN;
            float4 o = float4(0, 0, EBIG, nx > 0 ? float(nmov) / float(nr * ((nx + vst - 1) / vst)) : 0.0);
            if (i >= 0) o.xyz = float3(float(4 * (i % nxc - RX)), float(4 * (i / nxc - RD)), rc[0]);
            band[idx] = o;
            // The band's lowest score and the mean score of the compared candidates (band weight in kEdgeSelect = mean
            // - lowest)
            band[nAll + idx] = float4(rm[0], rn[0] > 0 ? rs[0] / float(rn[0]) : EBIG, 0, 0);
        }
    }

    // Choosing the motion (per segment and edge). Bands with a wide-search result and more than edgeMinFrac moving
    // pixels are known, and each known band's best value is a hypothesis. For every band that would be intact under it
    // (start at least 1.5|vertical half motion| + bottom rows), the excess = lowest score within ±edgeTol4 cells of the
    // hypothesis - that band's lowest score (at most edgeCap) is averaged with the band's weight (mean of its wide-
    // search scores - lowest, edgeWMean). Added to that: a damage penalty (edgeDam: by how much the median lowest score
    // of the bands the hypothesis calls damaged is below the median score of the intact bands at the hypothesis, at
    // most edgeCap), evidence from damaged bands that match a motion outside the tail 0..hypothesis (edgeTail,
    // EdgeOptions.tail), and the small-motion bias. The lowest wins. Bands within edgeSup of it (and the band that gave
    // it) are trusted and refined, starting from their lowest cell near the hypothesis.
    // One threadgroup per segment and edge (256 threads, up to 16 bands): (1) one thread per band pair (hypothesis
    // band, compared band) finds the costly lowest score, (2) one thread per hypothesis adds up its score, (3) thread 0
    // picks the lowest in band order, (4) one thread per trusted band finds its starting cell. Minimums do not depend
    // on order, so the result is the same as with one thread doing it all
    kernel void kEdgeSelect(constant Params& p [[buffer(0)]],
                            device const float* vol [[buffer(8)]],
                            device float4* band [[buffer(9)]],
                            constant int* bands [[buffer(10)]],
                            device int* sel [[buffer(11)]],
                            device float4* seg [[buffer(12)]],
                            uint2 tg [[threadgroup_position_in_grid]],
                            uint li [[thread_index_in_threadgroup]]) {
        threadgroup float tMin[16][16];
        threadgroup float tSc[16];
        threadgroup int tSup[16], tHx[16], tHd[16];
        threadgroup int tOk[16];
        threadgroup int tBest[3];
        int s = int(tg.x), e = int(tg.y);
        int NB = p.edgeNBand, RX = p.edgeR4x, RD = p.edgeR4y, T4 = p.edgeTol4;
        int nxc = 2 * RX + 1, nc = (2 * RD + 1) * nxc, nAll = 2 * NB * p.edgeSegN;
        int known = 0;
        for (int bi = 0; bi < NB; bi++) {
            float4 c = band[(e * NB + bi) * p.edgeSegN + s];
            if (c.z < EBIG && c.w >= p.edgeMinFrac) known |= 1 << bi;
        }
        // (1) Lowest score per band pair
        int ph = int(li) / 16, pb = int(li) % 16;
        if (ph < NB && pb < NB && (known & (1 << ph)) != 0 && (known & (1 << pb)) != 0) {
            float4 ch = band[(e * NB + ph) * p.edgeSegN + s];
            int hx4 = int(rint(ch.x / 4.0)), hd4 = int(rint(ch.y / 4.0));
            float D = p.edgeKT * float(abs(4 * hd4)) + float(eBot(e, p));
            device const float* v = vol + ((e * NB + pb) * p.edgeSegN + s) * nc;
            float m = EBIG;
            if (float(bands[pb]) < D) {
                if (p.edgeTail != 0) {
                    // Best score per cell from 0 to the hypothesis (±edgeTol4); (2) weighs it against the band's best
                    // score
                    int L = max(max(abs(hx4), abs(hd4)), 1);
                    for (int t = 0; t <= L; t++) {
                        int tx = int(rint(float(hx4 * t) / float(L))), td = int(rint(float(hd4 * t) / float(L)));
                        int ty0 = max(0, td + RD - T4), ty1 = min(2 * RD + 1, td + RD + T4 + 1);
                        int tx0 = max(0, tx + RX - T4), tx1 = min(2 * RX + 1, tx + RX + T4 + 1);
                        for (int y = ty0; y < ty1; y++)
                            for (int x = tx0; x < tx1; x++) m = min(m, v[y * nxc + x]);
                    }
                }
            } else {
                int y0 = max(0, hd4 + RD - T4), y1 = min(2 * RD + 1, hd4 + RD + T4 + 1);
                int xa = max(0, hx4 + RX - T4), xb = min(2 * RX + 1, hx4 + RX + T4 + 1);
                for (int y = y0; y < y1; y++)
                    for (int x = xa; x < xb; x++) m = min(m, v[y * nxc + x]);
            }
            tMin[ph][pb] = m;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // (2) Score per hypothesis, skipped when a lower band gave the same hypothesis
        if (int(li) < NB) {
            int hb = int(li);
            bool ok = false;
            float sc = 2.0 * EBIG;
            int sup = 0, hx4 = 0, hd4 = 0;
            if ((known & (1 << hb)) != 0) {
                float4 ch = band[(e * NB + hb) * p.edgeSegN + s];
                hx4 = int(rint(ch.x / 4.0)); hd4 = int(rint(ch.y / 4.0));
                bool dup = false;
                for (int k = 0; k < hb; k++) {
                    if ((known & (1 << k)) == 0) continue;
                    float4 ck = band[(e * NB + k) * p.edgeSegN + s];
                    dup = dup || (int(rint(ck.x / 4.0)) == hx4 && int(rint(ck.y / 4.0)) == hd4);
                }
                if (!dup) {
                    float D = p.edgeKT * float(abs(4 * hd4)) + float(eBot(e, p));
                    float exs = 0, exw = 0, ws = 0, tail = 0;
                    float cv[16], dm[16];
                    int exn = 0, ndm = 0;
                    for (int bi = 0; bi < NB; bi++) {
                        if ((known & (1 << bi)) == 0) continue;
                        float2 bs = band[nAll + (e * NB + bi) * p.edgeSegN + s].xy;
                        if (float(bands[bi]) < D) {
                            dm[ndm++] = bs.x;
                            if (p.edgeTail != 0) {
                                float vt = tMin[hb][bi];
                                if (vt < EBIG) {
                                    float q = clamp((vt / max(bs.x, p.edgeTau) - p.edgeRatioLo) / (p.edgeRatioHi - p.edgeRatioLo), 0.0, 1.0);
                                    tail += max(bs.y - bs.x, 0.0) * q * min(vt - bs.x, p.edgeCap);
                                }
                            }
                            continue;
                        }
                        float m = tMin[hb][bi];
                        float ex = m < EBIG ? min(m - bs.x, p.edgeCap) : p.edgeCap;
                        float wb = max(bs.y - bs.x, 0.0);
                        exs += ex;
                        exw += wb * ex;
                        ws += wb;
                        cv[exn++] = m;
                        if (ex <= p.edgeSup || bi == hb) sup |= 1 << bi;
                    }
                    if (exn > 0) {
                        float pen = 0.0;
                        if (p.edgeDam != 0 && ndm > 0) pen = min(max(0.0, eMedian(cv, exn) - eMedian(dm, ndm)), p.edgeCap);
                        float exm = (p.edgeWMean != 0 && ws > 1e-6) ? (exw + tail) / ws : exs / float(exn);
                        sc = exm + pen + p.edgeLambda * 4.0 * float(abs(hx4) + abs(hd4));
                        ok = true;
                    }
                }
            }
            tOk[hb] = ok ? 1 : 0; tSc[hb] = sc; tSup[hb] = sup; tHx[hb] = hx4; tHd[hb] = hd4;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // (3) Lowest hypothesis in band order (ties go to the lower band)
        if (li == 0) {
            int bestSup = 0, bhx = 0, bhd = 0;
            float bestSc = 2.0 * EBIG;
            for (int hb = 0; hb < NB; hb++)
                if (tOk[hb] != 0 && tSc[hb] < bestSc) { bestSc = tSc[hb]; bestSup = tSup[hb]; bhx = tHx[hb]; bhd = tHd[hb]; }
            tBest[0] = bestSup; tBest[1] = bhx; tBest[2] = bhd;
            sel[e * p.edgeSegN + s] = bestSup;
            seg[(e * p.edgeSegN + s) * 2 + 1] = float4(bestSup != 0 ? 1.0 : 0.0, bestSup != 0 ? bestSc : 0.0, float(bestSup), 0);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // (4) Starting cell of the refinement per trusted band
        int bestSup = tBest[0], bhx = tBest[1], bhd = tBest[2];
        int bi = int(li);
        if (bi < NB && (bestSup & (1 << bi)) != 0) {
            int y0 = max(0, bhd + RD - T4), y1 = min(2 * RD + 1, bhd + RD + T4 + 1);
            int xa = max(0, bhx + RX - T4), xb = min(2 * RX + 1, bhx + RX + T4 + 1);
            int idx = (e * NB + bi) * p.edgeSegN + s;
            device const float* v = vol + idx * nc;
            float m = 2.0 * EBIG;
            int my = y0, mx = xa;
            for (int y = y0; y < y1; y++)
                for (int x = xa; x < xb; x++)
                    if (v[y * nxc + x] < m) { m = v[y * nxc + x]; my = y; mx = x; }
            float4 c = band[idx];
            band[idx] = float4(float(4 * (mx - RX)), float(4 * (my - RD)), c.z, c.w);
        }
    }

    // Full-size refinement (one threadgroup = one segment, one trusted band, one edge): ±2 pixels around the start in
    // 0.5 steps (81 candidates), compared on the same rows of the band (every second pixel across) at moving pixels (S
    // above edgeTau) only. Candidates that compare less than half of the moving pixels or whose vertical half motion
    // damages the band are dropped; if all are dropped, the start stays
    // (Splitting the band rows into 8 parts over 648 threads was tried and was slower.) Band rows every edgeFRowSt and the compared
    // pixels every edgeFColSt (EdgeOptions fineRowStep, fineColStep; 2 and 2 by default = 8 band rows at every fourth pixel).
    // Choosing among 25 candidates one pixel apart first and then their 8 neighbours was slower (two passes)
    kernel void kEdgeFine(texture2d<float, access::sample> pY [[texture(0)]],
                          texture2d<float, access::sample> cY [[texture(1)]],
                          texture2d<float, access::read> mY [[texture(2)]],
                          texture2d<float, access::read> st [[texture(3)]],
                          constant Params& p [[buffer(0)]],
                          device float4* band [[buffer(9)]],
                          constant int* bands [[buffer(10)]],
                          device const int* sel [[buffer(11)]],
                          uint3 tg [[threadgroup_position_in_grid]],
                          uint li [[thread_index_in_threadgroup]]) {
        threadgroup float tM[16][64];
        threadgroup uchar tMv[16][64];
        threadgroup float rc[128];
        threadgroup int ri[128];
        int s = int(tg.x), bi = int(tg.y), e = int(tg.z);
        if ((sel[e * p.edgeSegN + s] & (1 << bi)) == 0) return;
        int b = bands[bi], bh = min(p.edgeBandH, 16), nx = min(p.edgeSegW / 2, 64), x0 = s * p.edgeSegW;
        for (int i = int(li); i < bh * nx; i += 128) {
            int r = i / nx, c = i % nx;
            int x = x0 + 2 * c, d = b + r;
            int xc = min(x, p.w - 1);
            tM[r][c] = eQ(mY.read(uint2(xc, eRow(d, e, p))).r);
            tMv[r][c] = (x < p.w && float(st.read(uint2(xc, e * p.edgeK + d)).r) > p.edgeTau) ? 1 : 0;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // Band rows every edgeFRowSt and compared pixels every edgeFColSt (the moving pixel count too)
        int rst = p.edgeFRowSt, cst = p.edgeFColSt, tot = 0;
        for (int r = 0; r < bh; r += rst)
            for (int c = 0; c < nx; c += cst) tot += tMv[r][c];
        int nAll = 2 * p.edgeNBand * p.edgeSegN, idx = (e * p.edgeNBand + bi) * p.edgeSegN + s;
        float4 c0 = band[idx];
        float dl = eDMax(b, e, p);
        float best = 2.0 * EBIG;
        int bix = -1;
        if (li < 81) {
            float ax = c0.x + 0.5 * float(int(li) % 9 - 4), ad = c0.y + 0.5 * float(int(li) / 9 - 4);
            float sum = 0;
            int cnt = 0;
            for (int r = 0; r < bh; r += rst) {
                float d = float(b + r);
                float yp = eRowF(d - ad, e, p), yq = eRowF(d + ad, e, p);
                for (int c = 0; c < nx; c += cst) {
                    if (tMv[r][c] == 0) continue;
                    float x = float(x0 + 2 * c), xp = x - ax, xq = x + ax;
                    if (xp < 0.0 || xq < 0.0 || xp > float(p.w - 1) || xq > float(p.w - 1)) continue;
                    float m = tM[r][c];
                    sum += abs(m - YB(pY, xp, yp, p)) + abs(m - YB(cY, xq, yq, p));
                    cnt++;
                }
            }
            if (cnt > 0 && 2 * cnt >= tot && abs(ad) <= dl + 1e-6) { best = sum / float(cnt) + p.edgeLambda * (abs(ax) + abs(ad)); bix = int(li); }
        }
        rc[li] = best; ri[li] = bix;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint stp = 64; stp > 0; stp >>= 1) {
            if (li < stp) {
                float c2 = rc[li + stp];
                int i2 = ri[li + stp];
                if (i2 >= 0 && (ri[li] < 0 || c2 < rc[li] || (c2 == rc[li] && i2 < ri[li]))) { rc[li] = c2; ri[li] = i2; }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
        if (li == 0) {
            int i = ri[0];
            band[2 * nAll + idx] = i < 0 ? float4(c0.x, c0.y, EBIG, 0)
                                         : float4(c0.x + 0.5 * float(i % 9 - 4), c0.y + 0.5 * float(i / 9 - 4), rc[0], 0);
        }
    }

    // Line fit (per segment and edge): a(d) = c0 + slope·d through the refined half motion of the trusted bands (at
    // each band's middle distance). slope = median of the slopes of band pairs more than edgeGSep apart (clamped to
    // ±edgeGMax, 0 without pairs), c0 = median of (value - slope·distance)
    kernel void kEdgeLine(constant Params& p [[buffer(0)]],
                          device const float4* band [[buffer(9)]],
                          constant int* bands [[buffer(10)]],
                          device const int* sel [[buffer(11)]],
                          device float4* seg [[buffer(12)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int s = int(gid.x), e = int(gid.y);
        if (s >= p.edgeSegN || e > 1) return;
        int mask = sel[e * p.edgeSegN + s];
        float4 line = float4(0);
        if (mask != 0) {
            int nAll = 2 * p.edgeNBand * p.edgeSegN;
            float dd[16], vx[16], vy[16];
            int n = 0;
            for (int bi = 0; bi < p.edgeNBand && n < 16; bi++) {
                if ((mask & (1 << bi)) == 0) continue;
                float4 f = band[2 * nAll + (e * p.edgeNBand + bi) * p.edgeSegN + s];
                dd[n] = float(bands[bi]) + 0.5 * float(p.edgeBandH);
                vx[n] = f.x; vy[n] = f.y;
                n++;
            }
            float2 sl = float2(0);
            if (p.edgePersp != 0 && n >= 2) {
                float sx[120], sy[120];
                int m = 0;
                for (int i = 0; i < n; i++)
                    for (int j = i + 1; j < n; j++)
                        if (abs(dd[j] - dd[i]) >= p.edgeGSep) {
                            sx[m] = (vx[j] - vx[i]) / (dd[j] - dd[i]);
                            sy[m] = (vy[j] - vy[i]) / (dd[j] - dd[i]);
                            m++;
                        }
                if (m > 0) sl = clamp(float2(eMedian(sx, m), eMedian(sy, m)), -p.edgeGMax, p.edgeGMax);
            }
            float rx[16], ry[16];
            for (int k = 0; k < n; k++) { rx[k] = vx[k] - sl.x * dd[k]; ry[k] = vy[k] - sl.y * dd[k]; }
            line = float4(eMedian(rx, n), eMedian(ry, n), sl.x, sl.y);
        }
        seg[(e * p.edgeSegN + s) * 2] = line;
    }

    // Half motion of known segment ks[t] at row d: with more than three known segments, the median of the three in a
    // row that contain ks[t] (the last three at either end; edgeMed, removes a single segment's outlier), clamped to
    // the search range
    inline float2 eKnownA(device const float4* seg, thread const int* ks, int nk, int t, float d, int e, constant Params& p) {
        float4 l = seg[(e * p.edgeSegN + ks[t]) * 2];
        float2 v = l.xy + l.zw * d;
        if (p.edgeMed != 0 && nk >= 3) {
            int t0 = clamp(t - 1, 0, nk - 3);
            float4 la = seg[(e * p.edgeSegN + ks[t0]) * 2], lb = seg[(e * p.edgeSegN + ks[t0 + 1]) * 2], lc = seg[(e * p.edgeSegN + ks[t0 + 2]) * 2];
            float2 a = la.xy + la.zw * d, b = lb.xy + lb.zw * d, c = lc.xy + lc.zw * d;
            v = float2(eMed3(a.x, b.x, c.x), eMed3(a.y, b.y, c.y));
        }
        float2 lim = float2(4.0 * float(p.edgeR4x), 4.0 * float(p.edgeR4y));
        return clamp(v, -lim, lim);
    }

    // Half motion per pixel (x, d rows from the edge): linear between the centers of the known segments and held beyond
    // the first and last (as numpy.interp). 0 when no segment is known
    kernel void kEdgeMotion(constant Params& p [[buffer(0)]],
                            device const float4* seg [[buffer(12)]],
                            texture2d<float, access::write> am [[texture(0)]],
                            uint3 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), d = int(gid.y), e = int(gid.z);
        if (x >= p.w || d >= p.edgeNMax || e > 1) return;
        int ks[64];
        int nk = 0;
        for (int s = 0; s < p.edgeSegN && nk < 64; s++)
            if (seg[(e * p.edgeSegN + s) * 2 + 1].x > 0.5) ks[nk++] = s;
        float2 a = float2(0);
        if (nk > 0) {
            float xq = float(x) + 0.5, sw = float(p.edgeSegW), fd = float(d);
            if (xq <= (float(ks[0]) + 0.5) * sw) {
                a = eKnownA(seg, ks, nk, 0, fd, e, p);
            } else if (xq >= (float(ks[nk - 1]) + 0.5) * sw) {
                a = eKnownA(seg, ks, nk, nk - 1, fd, e, p);
            } else {
                int t = 0;
                while (t < nk - 2 && (float(ks[t + 1]) + 0.5) * sw < xq) t++;
                float xa = (float(ks[t]) + 0.5) * sw, xb = (float(ks[t + 1]) + 0.5) * sw;
                a = mix(eKnownA(seg, ks, nk, t, fd, e, p), eKnownA(seg, ks, nk, t + 1, fd, e, p), (xq - xa) / (xb - xa));
            }
        }
        am.write(float4(a, 0, 0), uint2(x, e * p.edgeNMax + d));
    }

    // Chroma moved value and pull (per chroma sample, from the motion and source weights at the even luma position): P(x-a/2) and C(x+a/2)
    // blended by source weight (the in-place mean without sources); kEdgeFill blends it with the in-place mean by that pixel's static weight.
    // The pull toward 0 (fill value - M, the smaller of Cb and Cr; both are large where the engine read outside the picture as 0) uses a fill
    // value from the single-pixel refutation (this shader runs over every row, so the windowed refutation would be heavy). For keeping the
    // engine's pixel (edgeTailM) it also records whether either chroma plane of the engine's pixel is more than edgeDetC below every candidate
    // (the same position in P and C, and the moved values inside the picture): a trace of reading 0 outside the picture. Requiring both planes
    // missed green with only Cr pulled far
    kernel void kEdgeChroma(texture2d<float, access::read> pC [[texture(0)]],
                            texture2d<float, access::read> cC [[texture(1)]],
                            texture2d<float, access::read> mC [[texture(2)]],
                            texture2d<float, access::read> st [[texture(3)]],
                            texture2d<float, access::read> am [[texture(4)]],
                            texture2d<float, access::write> ch [[texture(5)]],
                            texture2d<float, access::read> pY [[texture(6)]],
                            texture2d<float, access::read> cY [[texture(7)]],
                            texture2d<float, access::read> hud [[texture(8)]],
                            constant Params& p [[buffer(0)]],
                            uint3 gid [[thread_position_in_grid]]) {
        int cx = int(gid.x), dc = int(gid.y), e = int(gid.z), nc = p.edgeNMax / 2;
        if (cx >= p.w / 2 || dc >= nc || e > 1) return;
        int x = 2 * cx, d = 2 * dc;
        float2 a = am.read(uint2(x, e * p.edgeNMax + d)).xy;
        float wP, wC, wst;
        if (p.edgeRefW != 0 && p.edgeRefute != 0) {
            EEv v = eEvid(st, hud, pY, cY, x, d, e, a, p);
            wP = v.wP;
            wC = v.wC;
            float w0, g;
            bool ver;
            wst = eWstV(st, x, d, e, v, abs(v.vP - v.vC), v.wP >= v.wC ? v.d1P : v.d1C, w0, g, ver, p);
        } else {
            float xp = float(x) - a.x, dp = float(d) - a.y, xq = float(x) + a.x, dq = float(d) + a.y;
            wP = eWin(st, hud, pY, xp, dp, 0, e, -2.0 * a, true, p);
            wC = eWin(st, hud, cY, xq, dq, 1, e, 2.0 * a, true, p);
            wst = eWstAt(st, hud, pY, cY, x, d, e, a, wP, wC, p);
        }
        uint2 q = uint2(cx, eRowC(dc, e, p));
        float2 pc = eQ2(pC.read(q).rg), cc = eQ2(cC.read(q).rg);
        float2 sc = 0.5 * (pc + cc);
        float2 mv = sc, vp = float2(0.0), vq = float2(0.0);
        float ws = wP + wC;
        if (ws > 0.0) {
            vp = eCbil(pC, float(cx) - 0.5 * a.x, float(dc) - 0.5 * a.y, e, p);
            vq = eCbil(cC, float(cx) + 0.5 * a.x, float(dc) + 0.5 * a.y, e, p);
            mv = (vp * wP + vq * wC) / ws;
        }
        float2 nv = wst * sc + (1.0 - wst) * mv;
        float2 m = eQ2(mC.read(q).rg);
        float2 lo = min(pc, cc);
        if (wP > 0.0) lo = min(lo, vp);
        if (wC > 0.0) lo = min(lo, vq);
        float dmg = (m.x < lo.x - p.edgeDetC || m.y < lo.y - p.edgeDetC) ? 1.0 : 0.0;
        ch.write(float4(mv, min(nv.x - m.x, nv.y - m.y), dmg), uint2(cx, e * nc + dc));
    }

    // How far the pull toward 0 reaches from the edge (per chroma column): the pull averaged over 5 chroma samples
    // across counts when above edgeDetC. Scanning from the edge, stop after more than edgeDetGap chroma rows without
    // it. Result = the last chroma row with the pull, as a luma row (2·row + 2), 0 if none
    kernel void kEdgeExt(texture2d<float, access::read> ch [[texture(0)]],
                         constant Params& p [[buffer(0)]],
                         device int* ext [[buffer(13)]],
                         uint2 gid [[thread_position_in_grid]]) {
        int cx = int(gid.x), e = int(gid.y), cw = p.w / 2, nc = p.edgeNMax / 2;
        if (cx >= cw || e > 1) return;
        int last = -1, gap = 0;
        if (p.edgeDet != 0) {
            for (int r = 0; r < nc; r++) {
                float s = 0;
                for (int i = -2; i <= 2; i++) s += ch.read(uint2(clamp(cx + i, 0, cw - 1), e * nc + r)).z;
                if (s / 5.0 > p.edgeDetC) { last = r; gap = 0; } else gap++;
                if (gap > p.edgeDetGap) break;
            }
        }
        ext[e * cw + cx] = last >= 0 ? 2 * last + 2 : 0;
    }

    // Rows to fill per luma column: the larger of 1.5 x the vertical half motion at the edge + bottom rows (the damage tail) and the pull rows
    // (largest within 16 pixels, averaged over 33 pixels, rounded up, + 2 rows, so they run on smoothly across), at most edgeNMax. The pull rows
    // are also written to the second half of rows (kEdgeFill keeps the engine's pixel only outside them)
    kernel void kEdgeRows(texture2d<float, access::read> am [[texture(0)]],
                          constant Params& p [[buffer(0)]],
                          device const int* ext [[buffer(13)]],
                          device int* rows [[buffer(14)]],
                          uint2 gid [[thread_position_in_grid]]) {
        int x = int(gid.x), e = int(gid.y);
        if (x >= p.w || e > 1) return;
        float ad0 = am.read(uint2(x, e * p.edgeNMax)).y;
        int n = min(p.edgeNMax, int(ceil(p.edgeKT * abs(ad0) - 0.001)) + eBot(e, p)), nd = 0;
        if (p.edgeDet != 0) {
            int cw = p.w / 2;
            float sum = 0;
            for (int j = -16; j <= 16; j++) {
                int xj = clamp(x + j, 0, p.w - 1);
                int lo = clamp(xj - 16, 0, p.w - 1) / 2, hi = clamp(xj + 16, 0, p.w - 1) / 2;
                int mx = 0;
                for (int c = lo; c <= hi; c++) mx = max(mx, ext[e * cw + c]);
                sum += float(mx);
            }
            float sm = sum / 33.0;
            if (sm > 0.0) { nd = int(ceil(sm)) + 2; n = min(p.edgeNMax, max(n, nd)); }
        }
        rows[e * p.w + x] = n;
        rows[2 * p.w + e * p.w + x] = nd;
    }

    // Mean over the usable cells (bit) of the 3x3 window centred on the pixel inside kEdgeFill's threadgroup (16x16 pixels with evidence 1 pixel
    // around), cells clamped into the picture as in the prototype's box3 (EBIG if none). Cell (r, c) = evidence at (x0 - 1 + c, d0 - 1 + r)
    // clamped. The best window around the pixel is not used: a one-row black bar at the edge picked the moving bright rows above it and was
    // brightened
    #define EF_T 18
    inline float eWinMean(threadgroup const float* t, threadgroup const uchar* fl, uint bit, int x, int d, int x0, int d0, int w, int nm) {
        float sum = 0.0, n = 0.0;
        for (int v = -1; v <= 1; v++)
            for (int u = -1; u <= 1; u++) {
                int k = (clamp(d + v, 0, nm - 1) - (d0 - 1)) * EF_T + (clamp(x + u, 0, w - 1) - (x0 - 1));
                if ((fl[k] & bit) != 0) { sum += t[k]; n += 1.0; }
            }
        return n > 0.5 ? sum / n : EBIG;
    }

    // Fill (16x16 threadgroups of pixels x, d rows from the edge; only pixels within their column's rows to fill): P(x-a) and C(x+a) blended by
    // source weight (the in-place mean if both are 0), then blended with the in-place mean (P+C)/2 by the static weight. Refutation verdicts are
    // weighted by source trust (edgeRefW) and the refutation is the mean over the 3x3 window centred on the pixel (edgeRefWin, with the evidence
    // 1 pixel around the tile kept in threadgroup memory). In the tail rows, when stillness, the moved value and both one-step checks are all
    // refuted and the engine's pixel shows no trace of reading 0 outside the picture, the engine's pixel is kept (edgeTailM). Chroma: the pixel
    // at an even row and column blends kEdgeChroma's moved chroma with the in-place mean by the same static weight
    kernel void kEdgeFill(texture2d<float, access::read> pY [[texture(0)]],
                          texture2d<float, access::read> cY [[texture(1)]],
                          texture2d<float, access::read_write> mY [[texture(2)]],
                          texture2d<float, access::read_write> mC [[texture(3)]],
                          texture2d<float, access::read> st [[texture(4)]],
                          texture2d<float, access::read> am [[texture(5)]],
                          texture2d<float, access::read> ch [[texture(6)]],
                          texture2d<float, access::read> pC [[texture(7)]],
                          texture2d<float, access::read> cC [[texture(8)]],
                          texture2d<float, access::read> hud [[texture(9)]],
                          constant Params& p [[buffer(0)]],
                          device atomic_uint* counters [[buffer(1)]],
                          device const int* rows [[buffer(14)]],
                          uint3 tg [[threadgroup_position_in_grid]],
                          uint3 lid [[thread_position_in_threadgroup]]) {
        threadgroup float tPair[EF_T * EF_T], tD1[EF_T * EF_T], tD1P[EF_T * EF_T], tD1C[EF_T * EF_T];
        threadgroup float tWP[EF_T * EF_T], tWC[EF_T * EF_T], tVP[EF_T * EF_T], tVC[EF_T * EF_T];
        threadgroup uchar tFl[EF_T * EF_T];
        threadgroup atomic_uint tAny;
        int e = int(tg.z), x0 = int(tg.x) * 16, d0 = int(tg.y) * 16, nm = p.edgeNMax;
        int li = int(lid.y) * 16 + int(lid.x);
        int x = x0 + int(lid.x), d = d0 + int(lid.y);
        bool mine = e <= 1 && x < p.w && d < nm && d < rows[e * p.w + min(x, p.w - 1)];
        if (li == 0) atomic_store_explicit(&tAny, 0u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (mine) atomic_store_explicit(&tAny, 1u, memory_order_relaxed);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (atomic_load_explicit(&tAny, memory_order_relaxed) == 0u) return;
        bool refw = p.edgeRefW != 0 && p.edgeRefute != 0;
        bool win = refw && p.edgeRefWin != 0;
        if (win) {
            for (int k = li; k < EF_T * EF_T; k += 256) {
                int xx = clamp(x0 - 1 + k % EF_T, 0, p.w - 1), dd = clamp(d0 - 1 + k / EF_T, 0, nm - 1);
                EEv v = eEvid(st, hud, pY, cY, xx, dd, e, am.read(uint2(xx, e * nm + dd)).xy, p);
                tPair[k] = abs(v.vP - v.vC);
                tD1[k] = v.wP >= v.wC ? v.d1P : v.d1C;
                tD1P[k] = v.d1P;
                tD1C[k] = v.d1C;
                tWP[k] = v.wP; tWC[k] = v.wC; tVP[k] = v.vP; tVC[k] = v.vC;
                tFl[k] = uchar(v.fl);
            }
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (!mine) return;
        float2 a = am.read(uint2(x, e * nm + d)).xy;
        float wP, wC, vP, vC, wst, w0 = 0.0, g = 0.0, d1PX = 0.0, d1CX = 0.0;
        bool ver = false;
        uint fl = 0u;
        if (win) {
            int kc = (int(lid.y) + 1) * EF_T + int(lid.x) + 1;
            EEv v;
            v.wP = tWP[kc]; v.wC = tWC[kc]; v.vP = tVP[kc]; v.vC = tVC[kc]; v.d1P = tD1P[kc]; v.d1C = tD1C[kc]; v.fl = uint(tFl[kc]);
            fl = v.fl;
            float pairW = eWinMean(tPair, tFl, EV_BOTH, x, d, x0, d0, p.w, nm);
            float d1W = eWinMean(tD1, tFl, EV_D1, x, d, x0, d0, p.w, nm);
            d1PX = eWinMean(tD1P, tFl, EV_P2, x, d, x0, d0, p.w, nm);
            d1CX = eWinMean(tD1C, tFl, EV_C2, x, d, x0, d0, p.w, nm);
            wst = eWstV(st, x, d, e, v, pairW < EBIG ? pairW : tPair[kc], d1W < EBIG ? d1W : tD1[kc], w0, g, ver, p);
            wP = v.wP; wC = v.wC; vP = v.vP; vC = v.vC;
        } else if (refw) {
            EEv v = eEvid(st, hud, pY, cY, x, d, e, a, p);
            fl = v.fl;
            d1PX = v.d1P;
            d1CX = v.d1C;
            wst = eWstV(st, x, d, e, v, abs(v.vP - v.vC), v.wP >= v.wC ? v.d1P : v.d1C, w0, g, ver, p);
            wP = v.wP; wC = v.wC; vP = v.vP; vC = v.vC;
        } else {
            float xp = float(x) - a.x, dp = float(d) - a.y, xq = float(x) + a.x, dq = float(d) + a.y;
            wP = eWin(st, hud, pY, xp, dp, 0, e, -2.0 * a, true, p);
            wC = eWin(st, hud, cY, xq, dq, 1, e, 2.0 * a, true, p);
            vP = 0.0; vC = 0.0;
            if (wP + wC > 0.0) { vP = eYbil(pY, xp, dp, e, p); vC = eYbil(cY, xq, dq, e, p); }
            wst = eWstAt(st, hud, pY, cY, x, d, e, a, wP, wC, p);
        }
        uint2 q = uint2(x, eRow(d, e, p));
        float sv = 0.5 * (eQ(pY.read(q).r) + eQ(cY.read(q).r));
        float mv = sv, ws = wP + wC;
        if (ws > 0.0) mv = (vP * wP + vC * wC) / ws;
        float v = wst * sv + (1.0 - wst) * mv;
        float m0 = eQ(mY.read(q).r);
        float km = 0.0;
        // Keep the engine's pixel only in the tail rows: not where the engine reads outside the picture (the edge's vertical half motion plus the
        // bottom rows) nor in the pull rows (on all fill rows it brought back the engine's green rows in fast scenes), and not when the engine's
        // luma or a chroma plane is more than edgeDetC below every candidate (a trace of reading 0 outside the picture)
        int must = max(int(ceil(abs(am.read(uint2(x, e * nm)).y) - 0.001)) + eBot(e, p), rows[2 * p.w + e * p.w + x]);
        float loY = min(eQ(pY.read(q).r), eQ(cY.read(q).r));
        if (wP > 0.0) loY = min(loY, vP);
        if (wC > 0.0) loY = min(loY, vC);
        if (refw && p.edgeTailM != 0 && d >= must && m0 >= loY - p.edgeDetC && ch.read(uint2(x / 2, e * (nm / 2) + d / 2)).w < 0.5) {
            float r = p.edgeTauHi - p.edgeTau;
            float fP = (fl & EV_P2) != 0 ? clamp((d1PX - p.edgeTau) / r, 0.0, 1.0) : 1.0;
            float fC = (fl & EV_C2) != 0 ? clamp((d1CX - p.edgeTau) / r, 0.0, 1.0) : 1.0;
            km = min(min(1.0 - w0, ver ? g : 1.0), min(fP, fC));
            v = km * m0 + (1.0 - km) * v;
        }
        mY.write(float4(v / 255.0, 0, 0, 1), q);
        if (abs(v - m0) > float(p.countMin)) atomic_fetch_add_explicit(&counters[9], 1u, memory_order_relaxed);
        if ((x & 1) != 0 || (d & 1) != 0) return;
        int cx = x / 2, dc = d / 2;
        if (dc >= nm / 2) return;
        uint2 qc = uint2(cx, eRowC(dc, e, p));
        float2 sc = 0.5 * (eQ2(pC.read(qc).rg) + eQ2(cC.read(qc).rg));
        float2 nv = wst * sc + (1.0 - wst) * ch.read(uint2(cx, e * (nm / 2) + dc)).xy;
        if (km > 0.0) nv = km * eQ2(mC.read(qc).rg) + (1.0 - km) * nv;
        mC.write(float4(nv / 255.0, 0, 1), qc);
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
    """
}
