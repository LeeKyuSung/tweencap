import CoreVideo
import Foundation

/// Repairs in-between frames.
///
/// The interpolation engine (VTFrameProcessor) estimates motion for the whole picture and ruins the in-between frame in
/// two situations. Only then is the frame (or part of it) repaired from the real frames.
/// 1. Scene cut: when the real frames before and after show different scenes, the result is the two scenes melted
///    together → output the previous real frame instead (the old scene lasts 33 ms longer and the cut lands where it
///    would at 30 fps).
/// 2. On-screen text (subtitles, prompts, HUD, phone screens, maps) that the engine smears, tears or doubles.
///
/// Two methods handle 2 (`Options.method`):
/// - `pixel` (default): decides per pixel on the GPU (StaticFixGPU, Metal), anywhere on screen, after the CPU has judged
///   the frame pair (scene cut, whole-picture pan, subtitle change, moving markers and text rows):
///   (a) textured pixels (letter strokes, outlines) that are the same in both real frames keep their real value; the
///       background around them stays interpolated (60 fps),
///   (b) when most of the picture moves as one piece (panning a full-screen map), the shift is measured on the CPU and
///       the average of the two real frames, each moved halfway, is used,
///   (c) when a subtitle appears, disappears or changes, only its letter pixels and 3 pixels around them come from a
///       real frame (not while the picture pans),
///   (d) cyan markers that follow objects and rows of text attached to moving objects are drawn whole at the halfway
///       position.
/// - `tile` (the earlier method): works only inside the subtitle band.
///   (a) static subtitle text gets darker in the in-between frame (background motion drags across the letters and
///       smears them) or shifted letter fragments appear next to the text,
///   (b) a subtitle appears, disappears or changes (the old text stays half visible)
///   → replace the subtitle area (16x16 tiles with text plus one tile around them) with the previous real frame,
///   blending the edges over 16 pixels. Intact subtitles are left alone. The replaced boxes stay at 30 fps, which
///   shows as a still rectangle around the words on a moving background; `pixel` has no such boxes.
///
/// Frame analysis runs on the CPU. Handles 8-bit 4:2:0 biplanar (420v, 420f — the app's low-latency interpolation) and
/// 16-bit float RGBA (RGhA, used by frame rate conversion). Other formats are passed through unchanged. Moving markers
/// and text rows are handled for 4:2:0 only.
public final class MidFixer {
    /// How text is repaired: tile = replace 16x16 tiles of the subtitle band, pixel = per pixel on the whole screen
    public enum Method: String, Sendable { case tile, pixel }

    public struct Options: Sendable {
        public var sceneCut = true
        public var subtitle = true
        public var method: Method = .pixel
        /// Subtitle band, as fractions of the picture. Tuned for subtitles near the bottom of a 1080p game picture
        /// (roughly y 900 to 1020).
        public var bandX0 = 0.15
        public var bandX1 = 0.85
        public var bandY0 = 0.80
        public var bandY1 = 0.97
        /// Scene cut: the mean luma of 16x16 tiles of the two real frames is compared after aligning them for camera
        /// movement (±128 px horizontally, ±80 px vertically). If the remaining difference rg (0 to 255) is at least
        /// cutHard, it is a cut. Dark cutscenes can show only about 20 even at a cut, so it is also a cut when rg is at
        /// least cutResidual, the per-tile residual rl after a further one-tile alignment is at least cutLocal, and the
        /// luma histogram difference hist is at least cutHist. Fast camera pans reached rg 20 but stayed under rl 8 and
        /// hist 0.07. On test footage every cut was caught (including dark cuts ffmpeg's scene filter missed) and no
        /// non-cut frame was treated as a cut.
        /// Whether the in-between frame is a 50/50 blend (blend) is only recorded: frame rate conversion blends at cuts
        /// (0.4 to 0.65), but low-latency interpolation breaks in other ways (0.96 to 3.8), so it is not usable here.
        public var cutHard = 30.0
        public var cutResidual = 12.0
        public var cutLocal = 9.0
        public var cutHist = 0.09
        /// A subtitle text pixel: luma (16 to 235 scale) at least textY, almost no color (|Cb-128| and |Cr-128| at most
        /// textChroma; for RGBA the channel spread at most textChroma/128), and a dark pixel (outline or shadow, luma at
        /// most outlineY) within outlineRadius pixels both horizontally and vertically.
        /// Setting outlineY to 255 disables the outline check.
        public var textY = 185
        public var textChroma = 20
        public var outlineY = 100
        public var outlineRadius = 4
        /// A 16x16 tile with at least tileMin text pixels is a text tile. A tile row needs at least rowTilesMin text tiles
        /// to count as a subtitle line (filters out lone bright objects).
        public var tileMin = 10
        public var rowTilesMin = 3
        /// (a) Per tile: in a tile with at least tileStaticMin static text pixels, if the share of those that got darker
        /// by more than tileDarkDrop in the in-between frame is at least tileDamageFrac, the tile is damaged. A tile with
        /// at least tileGhostMin text-like pixels that exist only in the in-between frame (no text pixel within one pixel
        /// in either real frame) is also damaged (shifted letter fragments).
        /// Judging the whole band at once missed frames where a single word was torn. Counting a drop of 30 also
        /// "repaired" intact frames whose stroke edges were just slightly soft (70% of in-between frames). With 60 and 25%
        /// torn frames and faint ghosts were caught and intact frames were not touched.
        public var tileStaticMin = 12
        public var tileDarkDrop = 60
        public var tileDamageFrac = 0.25
        public var tileGhostMin = 8
        /// (b) The subtitle changed when at least this many text tiles exist in only one of the two real frames
        public var changedTiles = 2
        /// Finding the speaker's name when the subtitle-change box is widened to the left. Names are often colored
        /// letters, which the neutral text test misses, so the first letters of the name were cut off.
        /// A tile is a name tile when it has at least nameTileMin colored pixels (outside textChroma) with luma at least
        /// nameY and a dark outline (luma at most nameOutlineY) both horizontally and vertically. From the first text
        /// tile, name tiles are joined to the left, skipping up to nameGapTiles empty tiles, for at most nameMaxTiles
        /// tiles. If the name reaches the left end of the band, the box is widened by namePadTiles more.
        public var nameY = 120
        public var nameOutlineY = 60
        public var nameTileMin = 8
        /// Empty tiles that may be skipped between the name and the text and between the letters of the name
        /// (a colon followed by a space left two empty tiles)
        public var nameGapTiles = 3
        public var nameMaxTiles = 16
        public var namePadTiles = 6
        /// Also measure the blend ratio (recorded only, not used for decisions). Reads the in-between frame once more,
        /// so it is off by default.
        public var measureBlend = false
        /// Per-pixel thresholds of the pixel method (see StaticFixGPU.Params; size, shift and subtitle box are filled
        /// in per call)
        public var pixel = StaticFixGPU.Params()
        /// Pixel method, whole-picture pan: among moving textured points (picked at quarter size, at most transPoints),
        /// if the share whose luma differs by at most transMatch after applying the found shift is at least
        /// transAccept, and the shift is at least transMinShift pixels, the picture is treated as panning.
        /// The search range is ±transRange pixels in both directions (map pans moved up to 37 pixels per frame).
        /// Matching share in tests: full-screen map pans 0.72 to 0.97 (303 of 305 frames at 0.7 or more); 3D scenes with
        /// a turning camera (driving, riding) 0.6 to 0.69. At 0.6 3D scenes were taken for pans too, hence 0.7.
        /// Flying over distant ground can exceed 0.7 (with small pixel changes).
        public var translation = true
        public var transAccept = 0.7
        /// The picture is split into 3x3 regions. Among regions with more than transRegionPoints points (or 1/30 of all),
        /// the second-lowest matching share must be at least this much for a pan (keeps 3D scenes from being taken for
        /// pans). In tests, of the frames otherwise taken for pans, 285 of 303 map-pan frames passed, 56 of 149 frames
        /// of a camera circling a person (nearly all large shifts that tore faces and hair were rejected), and 53 of 97
        /// flying frames. 0 disables this check
        public var transRegionMin = 0.65
        public var transRegionPoints = 30
        /// A frame that failed only the region check but still moved more than this (pixels) as one piece gets no
        /// subtitle-change repair (map place names were doubled)
        public var switchSkipShift = 8
        /// Subtitle change on or off (when text tiles in the band exist in only one real frame, the letter pixels of those
        /// rows come from the nearer real frame)
        public var subtitleSwitch = true
        /// Subtitle change: leave out tiles whose pattern moved with the scene (tileMotion). A text tile found in only one
        /// frame does not count as changed when its luma pattern matches somewhere within ±swMoveRange pixels in the
        /// other frame with a mean difference of at most swMoveSAD
        public var swMotion = true
        public var swMoveSAD = 30.0
        public var swMoveRange = 48
        /// Outline pixels compared: within swRing pixels of a letter pixel (any luma; the subtitle's own outline). Wider
        /// mixes in the background behind the subtitle; 0 lets a new subtitle on a white background match by chance
        public var swRing = 1
        /// A subtitle scrolling up one line: tiles that moved at most this much horizontally and more than this
        /// vertically do not count as explained by motion
        public var swScrollDX = 2
        public var swScrollDY = 8
        public var transMatch = 10
        public var transMinShift = 2
        public var transRange = 64
        public var transPoints = 3000
        public var transMinPoints = 150
        /// (Fallback, off by default) Output the previous real frame instead of compositing frames judged as a pan
        /// (30 fps during the pan). Kept in case the pan composite causes problems
        public var translationRepeat = false
        /// If the share matched at quarter size is below this, skip the full-size refinement and treat it as no pan
        /// (saves time in 3D scenes)
        public var transEarly = 0.0
        /// Pixel method: the frame counts as "repaired" when more than this many pixels changed luma by more than 48
        /// (visibly broken before). Low-latency interpolation slightly changes line and letter edges even when both real
        /// frames are identical (17,000 pixels changed by more than 12 on a still map), so small changes are not counted
        public var pixelMinChanged = 100
        /// Pixel method, moving markers: cyan interaction and destination markers that follow objects on screen broke in
        /// in-between frames. Cyan pixels at half size (pixel.tealY, tealCr, tealCb) are joined into blobs through
        /// 8-pixel cells (dropped when larger than markerMaxBox or smaller than markerMinPx). Blobs of the two frames
        /// are paired within markerRange pixels and 0.5 to 2 times the size; when the overlap of cyan pixels (IoU) is at
        /// least markerIoU and markerUniq times the second candidate, the marker is redrawn at the halfway position with
        /// that shift (StaticFixGPU kMark). The box reaches markerMargin times the blob size around it (distance text and
        /// the like). The minimap (bottom left: x below markerMiniX1, y above markerMiniY0) is excluded. 420v only
        public var markers = true
        public var markerRange = 150
        public var markerIoU = 0.35
        public var markerUniq = 1.25
        public var markerMargin = 0.7
        public var markerMaxBox = 112
        public var markerMinPx = 20
        public var markerMiniX1 = 0.245
        public var markerMiniY0 = 0.70
        /// Pixel method, moving text rows: a prompt attached to an object (button icons followed by an item name and
        /// price) broke while the camera turned. Text pixels at half size (the brightest of 2x2 at least txY, neutral
        /// within txChroma, with a dark pixel at most txOutY within 2 half-size pixels both left and right, or both above
        /// and below) are joined through 8-pixel cells (gaps up to 3 cells across and 1 down) into row blobs (dropped when
        /// wider than txMaxW or taller than txMaxH pixels, with fewer than txMinPts pixels, or when text pixels fill less
        /// than txDensity of the box). A row is paired with a blob of the next frame (within txRange pixels) by shifts
        /// that align centers and ends; the shift is accepted when the share of previous-frame text pixels landing on
        /// next-frame text pixels is at least txIoU and txUniq times that of any shift more than 6 pixels away.
        /// If the shift refined at full size is at least txMinShift pixels, the row is "moving text": around it no static
        /// pixel or subtitle-change repair is done, and at the halfway position (half the shift) pixels where the previous
        /// frame moved halfway and the next frame moved back halfway agree are drawn as their average (StaticFixGPU
        /// kTextMv). 420v only.
        /// A row is not added when its text box is also explained in place (within 1 pixel) and its drawing box
        /// (including the left extension) matches better in place (txStayCheck; identical text rows repeated in a list
        /// were paired with each other)
        public var textMoves = true
        public var txY = 180
        public var txChroma = 20
        public var txOutY = 110
        public var txMinPts = 24
        public var txMaxW = 720
        public var txMaxH = 96
        public var txRange = 200
        public var txIoU = 0.6
        public var txUniq = 1.25
        public var txMinShift = 2
        /// Margin around the box (pixels; letter outline and shadow). On the left txPadLeft (button icons in front of a
        /// prompt reached about 115 pixels before the text)
        public var txMargin = 8
        public var txPadLeft = 128
        /// The full-size refinement is accepted when, among letter-body pixels (luma at least txY), at least txMatchFrac
        /// differ by at most this (after removing a brightness change)
        public var txMatch = 24
        public var txMatchFrac = 0.5
        /// Static row check (off = no check): the row is treated as static and not added when the mean luma difference in
        /// place (within 1 pixel) is within txStayOwn times that of the found shift in the text box, and within
        /// txStayFrac times in the drawing box (including the left extension)
        public var txStayCheck = true
        /// In tests, false pairs in a phone list measured 0.22 to 1.14 (text box) and 0.08 to 0.47 (drawing box). Moving
        /// prompts and icons measured more than 1.01 in the drawing box when within 1.3 in the text box, and more than
        /// 1.5 in the text box when within 0.7 in the drawing box
        public var txStayOwn = 1.3
        public var txStayFrac = 0.7
        /// If the in-place match on the half-size text pixel map reaches this share, the row is treated as static
        /// without looking for a pair (change only for testing)
        public var txStayBits = 0.85
        /// Text pixels must fill at least this share of the blob box (half size) for a text row
        public var txDensity = 0.15
        /// At least this share of a blob's text pixels must be vertical-stroke pixels (outline left and right), and at
        /// least this share horizontal-stroke pixels (outline above and below)
        public var txStrokeMix = 0.3
        /// Top and bottom edge rows (StaticFixGPU kEdge): Apple's low-latency interpolation reads outside the top and
        /// bottom of the picture as 0 (green) at 1080 rows, so the edge rows of the in-between frame come out dark and
        /// green. They are filled from the real frames, moved by the motion of the edge band. 420v only.
        /// The motion is measured per edgeSegW-pixel-wide segment from changed textured points (at least edgeMinPoints;
        /// when there are more, edgeMaxPoints spread evenly) in the band 32 to 64 pixels in from the edge: widely at 1/8
        /// size within ±edgeRange/8, then refined by ±2 at 1/4 and full size (edgeMotion)
        public var edgeFill = true
        public var edgeSegW = 128
        public var edgeRange = 48
        public var edgeMinPoints = 12
        public var edgeMaxPoints = 64
        public init() {}
    }

    public enum Action: String, Sendable { case none, cut, subtitle = "sub", pixel = "px" }

    public struct Report: Sendable {
        public var action: Action = .none
        public var note = ""
        // Scene cut measurements
        public var r0 = 0.0, rg = 0.0, rl = 0.0, hist = 0.0, blend = 0.0
        public var shiftX = 0, shiftY = 0
        // Subtitle measurements (dark and ghost are whole-band ratios, for reference)
        public var staticText = 0, darkFrac = 0.0, ghostFrac = 0.0, changed = 0, textTiles = 0
        public var damagedTiles = 0, ghostTiles = 0, replaced = 0
        // Pixel method: pan (found shift, matching shares, points used, applied), subtitle change, changed pixels
        // (static, pan, change, total)
        public var tdx = 0, tdy = 0, tacc = 0.0, tacc4 = 0.0, tpoints = 0
        /// Pan: the second-lowest (used for the decision) and the lowest matching share of the 3x3 regions (regions with
        /// few points left out)
        public var tregion = 0.0, tregion1 = 0.0
        public var translated = false, switched = false
        public var pxStatic = 0, pxTrans = 0, pxSwitch = 0, pxTotal = 0, pxBig = 0
        /// Pixel method: ms spent on the CPU checks and the GPU repair
        public var cpuMS = 0.0, gpuMS = 0.0
        /// Split timings: per-frame data (thumbnail, text map, quarter-size luma), shift search, GPU kernel time
        public var infoMS = 0.0, shiftMS = 0.0, kernelMS = 0.0
        /// Moving markers: markers paired, pixels the GPU changed, pairing ms
        public var mk = 0, pxMark = 0, mkMS = 0.0
        /// Tiles the subtitle-change box was widened by toward the speaker's name (name tiles found left of the first
        /// text tile)
        public var nameTiles = 0
        /// Moving text rows: rows paired, shift of the largest of them (full size), row blobs in the previous frame,
        /// pixels the GPU changed, search ms
        public var tx = 0, txDX = 0, txDY = 0, txGroups = 0, pxText = 0, txMS = 0.0
        /// Tiles left out of the subtitle-change decision because their pattern moved with the scene
        public var swMoved = 0
        /// Moving repeated patterns: static candidate pixels whose in-between frame motion was searched, and those left
        /// out of the static pixels as a moving pattern
        public var repTried = 0, repMoving = 0
        /// Top and bottom edge rows: the most rows filled in the top and in the bottom band, luma pixels changed
        public var edgeTop = 0, edgeBot = 0, pxEdge = 0

        public static let header = "action\tr0\trg\trl\thist\tblend\tdx\tdy\tstatic\tdark\tghost\tchanged\ttext_tiles\tdamaged\tghost_tiles\treplaced\ttdx\ttdy\ttacc\ttacc4\ttpoints\ttrans\tswitch\tpx_static\tpx_trans\tpx_switch\tpx_total\tpx_big\tcpu_ms\tgpu_ms\tinfo_ms\tshift_ms\tkernel_ms\tmk\tpx_mark\tmk_ms\tname_tiles\ttregion\ttregion1\ttx\ttx_dx\ttx_dy\ttx_groups\tpx_text\ttx_ms\tsw_moved\trep_try\trep_moving\tedge_top\tedge_bot\tpx_edge\tnote"
        public var line: String {
            String(format: "%@\t%.2f\t%.2f\t%.2f\t%.3f\t%.3f\t%d\t%d\t%d\t%.4f\t%.4f\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%.3f\t%.3f\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%.2f\t%.2f\t%.2f\t%.2f\t%.2f\t%d\t%d\t%.2f\t%d\t%.3f\t%.3f\t%d\t%d\t%d\t%d\t%d\t%.2f\t%d\t%d\t%d\t%d\t%d\t%d\t%@",
                   action.rawValue, r0, rg, rl, hist, blend, shiftX, shiftY, staticText, darkFrac, ghostFrac,
                   changed, textTiles, damagedTiles, ghostTiles, replaced, tdx, tdy, tacc, tacc4, tpoints, translated ? 1 : 0, switched ? 1 : 0,
                   pxStatic, pxTrans, pxSwitch, pxTotal, pxBig, cpuMS, gpuMS, infoMS, shiftMS, kernelMS, mk, pxMark, mkMS, nameTiles, tregion, tregion1,
                   tx, txDX, txDY, txGroups, pxText, txMS, swMoved, repTried, repMoving, edgeTop, edgeBot, pxEdge, note)
        }
    }

    public var options: Options

    public init(options: Options = Options()) { self.options = options }

    /// Previous frame P, next frame C, interpolated frame M (same size and format). Returns the repaired frame:
    /// P itself at a cut, M repaired in place when text was fixed, otherwise M unchanged.
    /// With the pixel method, an app can instead call planPixel while the interpolation runs and applyPixel afterwards.
    public func fix(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer) -> (output: CVPixelBuffer, report: Report) {
        if options.method == .pixel { return fixPixel(previous: p, current: c, mid: m) }
        var rep = Report()
        guard options.sceneCut || options.subtitle else { return (m, rep) }
        let w = CVPixelBufferGetWidth(m), h = CVPixelBufferGetHeight(m)
        let fmt = CVPixelBufferGetPixelFormatType(m)
        guard CVPixelBufferGetWidth(p) == w, CVPixelBufferGetHeight(p) == h,
              CVPixelBufferGetWidth(c) == w, CVPixelBufferGetHeight(c) == h, w >= 64, h >= 64,
              CVPixelBufferGetPixelFormatType(p) == fmt, CVPixelBufferGetPixelFormatType(c) == fmt else {
            rep.note = "size or format differs"
            return (m, rep)
        }
        var output = m
        let ok: Bool? = Self.withPlanes(p, write: false) { pp in
            Self.withPlanes(c, write: false) { cp in
                Self.withPlanes(m, write: true) { mp in
                    let pInfo = frameInfo(p, pp, keepAsCurrent: false)
                    let cInfo = frameInfo(c, cp, keepAsCurrent: true)
                    if options.sceneCut, judgeCut(pInfo.thumb, cInfo.thumb, options.measureBlend ? Self.thumbnail(mp) : nil, &rep) {
                        rep.action = .cut
                        output = p
                        return true
                    }
                    if options.subtitle, let pt = pInfo.text, let ct = cInfo.text {
                        fixSubtitle(pp, mp, pt, ct, &rep)
                    }
                    return true
                } ?? false
            } ?? false
        }
        if ok != true { rep.note = "unsupported format (\(fourCC(fmt)))" }
        return (output, rep)
    }

    // MARK: - Per-frame data (the next frame's data is reused as the previous frame on the following call)

    private struct Thumb {
        let tw: Int
        let th: Int
        let v: [Float]
    }

    private struct TextMap {
        let x0: Int, y0: Int     // top-left of the band (pixels)
        let tw: Int, th: Int     // tiles across and down; tiles are 16x16
        let luma: [UInt8]        // band luma (0 to 255, video range)
        let core: [UInt8]        // 1 where the pixel is a text pixel
        let tile: [Int32]        // text pixels per tile
        let nameTile: [Int32]    // name candidate pixels per tile (colored, luma at least nameY, dark outline; to find names)
        var width: Int { tw * 16 }
        var height: Int { th * 16 }
    }

    private struct Info {
        let thumb: Thumb
        let text: TextMap?
        /// Pixel method: quarter-size luma (pan search)
        let small: Small?
        /// Pixel method: half-size cyan pixels and blobs (moving markers)
        let teal: TealMap?
        /// Pixel method: half-size text pixels and row blobs (moving text rows)
        let txt: TextLayer?
    }

    private struct TxGroup {
        var x0: Int, y0: Int, x1: Int, y1: Int  // half-size box (in pixels; x1 and y1 are one past the end)
        var n: Int
        var cx: Double, cy: Double
        /// Half-size pixel positions (y * w + x), evenly thinned when there are many
        var pts: [Int32]
    }

    private struct TextLayer {
        let w: Int, h: Int
        let bits: [UInt8]
        let groups: [TxGroup]
    }

    private struct TealGroup {
        var x0: Int, y0: Int, x1: Int, y1: Int  // half-size box (rounded out to 8-pixel cells)
        var n: Int
        var cx: Double, cy: Double
    }

    private struct TealMap {
        let w: Int, h: Int
        let bits: [UInt8]
        let groups: [TealGroup]
    }

    private struct Small {
        let w: Int, h: Int
        let v: [UInt8]
    }

    private var cached: (key: UnsafeMutableRawPointer, sig: [UInt8], info: Info)?

    private func frameInfo(_ pb: CVPixelBuffer, _ pl: Planes, keepAsCurrent: Bool) -> Info {
        let key = Unmanaged.passUnretained(pb).toOpaque()
        let sig = Self.signature(pl)
        if let c = cached, c.key == key, c.sig == sig {
            return c.info
        }
        let px = options.method == .pixel && options.subtitle
        let info = Info(thumb: Self.thumbnail(pl), text: options.subtitle ? textMap(pl) : nil,
                        small: px && options.translation ? Self.small(pl) : nil,
                        teal: px && options.markers && pl.kind == .yuv420 ? tealMap(pl) : nil,
                        txt: px && options.textMoves && pl.kind == .yuv420 ? textLayer(pl) : nil)
        if keepAsCurrent { cached = (key, sig, info) }
        return info
    }

    /// Pool buffers get reused, so the address alone does not identify a frame → also compare 64 grid luma samples
    private static func signature(_ p: Planes) -> [UInt8] {
        var s = [UInt8]()
        s.reserveCapacity(64)
        for gy in 0..<8 {
            let y = (gy * 2 + 1) * p.h / 16
            for gx in 0..<8 {
                s.append(p.luma((gx * 2 + 1) * p.w / 16, y))
            }
        }
        return s
    }

    // MARK: - Scene cuts

    /// Mean luma of 16x16 tiles (reads 4x4 points per tile)
    private static func thumbnail(_ p: Planes) -> Thumb {
        let tw = p.w / 16, th = p.h / 16
        var v = [Float](repeating: 0, count: tw * th)
        v.withUnsafeMutableBufferPointer { out in
            for by in 0..<th {
                for sy in stride(from: 2, to: 16, by: 4) {
                    let y = by * 16 + sy
                    for bx in 0..<tw {
                        let x = bx * 16
                        let s = Int(p.luma(x + 2, y)) + Int(p.luma(x + 6, y)) + Int(p.luma(x + 10, y)) + Int(p.luma(x + 14, y))
                        out[by * tw + bx] += Float(s)
                    }
                }
            }
            for i in 0..<out.count { out[i] /= 16 }
        }
        return Thumb(tw: tw, th: th, v: v)
    }

    private func judgeCut(_ a: Thumb, _ b: Thumb, _ m: Thumb?, _ rep: inout Report) -> Bool {
        let tw = a.tw, th = a.th
        guard b.tw == tw, b.th == th, tw > 20, th > 12 else { return false }
        var best = Float.infinity, bdx = 0, bdy = 0
        var r0: Float = 0
        a.v.withUnsafeBufferPointer { av in
            b.v.withUnsafeBufferPointer { bv in
                for dy in -5...5 {
                    for dx in -8...8 {
                        let x0 = max(0, -dx), x1 = min(tw, tw - dx)
                        let y0 = max(0, -dy), y1 = min(th, th - dy)
                        let n = (x1 - x0) * (y1 - y0)
                        var s: Float = 0
                        for y in y0..<y1 {
                            let ra = (y + dy) * tw + dx, rb = y * tw
                            for x in x0..<x1 { s += abs(bv[rb + x] - av[ra + x]) }
                        }
                        let d = s / Float(n)
                        if dx == 0 && dy == 0 { r0 = d }
                        if d < best { best = d; bdx = dx; bdy = dy }
                    }
                }
            }
        }
        // At the best shift, let every tile move one more tile (parallax or rotation, where the picture does not move
        // as a whole)
        var sl: Float = 0
        var nl = 0
        for y in 0..<th {
            for x in 0..<tw {
                var mn = Float.infinity
                for ey in -1...1 {
                    let yy = y + bdy + ey
                    if yy < 0 || yy >= th { continue }
                    for ex in -1...1 {
                        let xx = x + bdx + ex
                        if xx < 0 || xx >= tw { continue }
                        mn = min(mn, abs(b.v[y * tw + x] - a.v[yy * tw + xx]))
                    }
                }
                if mn.isFinite { sl += mn; nl += 1 }
            }
        }
        // Luma histogram difference (0 to 1)
        var ha = [Int](repeating: 0, count: 32), hb = [Int](repeating: 0, count: 32)
        for i in 0..<a.v.count {
            ha[min(31, max(0, Int(a.v[i]) >> 3))] += 1
            hb[min(31, max(0, Int(b.v[i]) >> 3))] += 1
        }
        var hd = 0
        for i in 0..<32 { hd += abs(ha[i] - hb[i]) }
        // How close the in-between frame is to a 50/50 blend of the two (recorded only)
        var ratio: Float = 0
        if let m, m.tw == tw, m.th == th {
            var eb: Float = 0, ep: Float = 0, ec: Float = 0
            for i in 0..<m.v.count {
                eb += abs(m.v[i] - 0.5 * (a.v[i] + b.v[i]))
                ep += abs(m.v[i] - a.v[i])
                ec += abs(m.v[i] - b.v[i])
            }
            let n = Float(m.v.count)
            ratio = (eb / n) / max(0.5, min(ep, ec) / n)
        }
        rep.r0 = Double(r0)
        rep.rg = Double(best)
        rep.rl = nl > 0 ? Double(sl / Float(nl)) : 0
        rep.hist = Double(hd) / Double(2 * a.v.count)
        rep.blend = Double(ratio)
        rep.shiftX = bdx * 16
        rep.shiftY = bdy * 16
        return rep.rg >= options.cutHard
            || (rep.rg >= options.cutResidual && rep.rl >= options.cutLocal && rep.hist >= options.cutHist)
    }

    // MARK: - Subtitles

    private func band(_ w: Int, _ h: Int) -> (x0: Int, y0: Int, tw: Int, th: Int)? {
        let x0 = Int(Double(w) * options.bandX0) & ~1
        let y0 = Int(Double(h) * options.bandY0) & ~1
        let tw = (Int(Double(w) * options.bandX1) - x0) / 16
        let th = (Int(Double(h) * options.bandY1) - y0) / 16
        guard tw >= 4, th >= 2, x0 >= 0, y0 >= 0, x0 + tw * 16 <= w, y0 + th * 16 <= h else { return nil }
        return (x0, y0, tw, th)
    }

    /// Luma of the band plus `margin` around it (edge pixels repeat outside the picture)
    private static func lumaRect(_ p: Planes, x0: Int, y0: Int, w: Int, h: Int, margin r: Int) -> [UInt8] {
        let W = w + 2 * r, H = h + 2 * r
        var out = [UInt8](repeating: 0, count: W * H)
        out.withUnsafeMutableBufferPointer { o in
            for j in 0..<H {
                let y = min(p.h - 1, max(0, y0 - r + j))
                for i in 0..<W {
                    let x = min(p.w - 1, max(0, x0 - r + i))
                    o[j * W + i] = p.luma(x, y)
                }
            }
        }
        return out
    }

    private func textMap(_ p: Planes) -> TextMap? {
        guard let b = band(p.w, p.h) else { return nil }
        let bw = b.tw * 16, bh = b.th * 16
        let r = max(0, options.outlineRadius)
        let lm = Self.lumaRect(p, x0: b.x0, y0: b.y0, w: bw, h: bh, margin: r)
        let W = bw + 2 * r
        var luma = [UInt8](repeating: 0, count: bw * bh)
        var core = [UInt8](repeating: 0, count: bw * bh)
        var tile = [Int32](repeating: 0, count: b.tw * b.th)
        var nameTile = [Int32](repeating: 0, count: b.tw * b.th)
        let ty = UInt8(clamping: options.textY), oy = UInt8(clamping: options.outlineY)
        let ny = UInt8(clamping: min(options.nameY, options.textY))
        let noy = UInt8(clamping: min(options.nameOutlineY, options.outlineY))
        let chroma = options.textChroma
        let checkOutline = options.outlineY < 255 && r > 0
        lm.withUnsafeBufferPointer { l in
            for yy in 0..<bh {
                let base = (yy + r) * W + r
                for xx in 0..<bw {
                    let v = l[base + xx]
                    luma[yy * bw + xx] = v
                    if v < ny { continue }
                    // Colored pixels are name candidates (only with a strong outline); neutral pixels are text candidates
                    // only from luma textY. The outline is not checked for neutral pixels darker than that
                    let neutral = p.neutral(b.x0 + xx, b.y0 + yy, chroma)
                    if neutral && v < ty { continue }
                    @inline(__always) func outlined(_ t: UInt8) -> Bool {
                        var dh = false, dv = false
                        var k = 1
                        while k <= r && !(dh && dv) {
                            if !dh && (l[base + xx - k] <= t || l[base + xx + k] <= t) { dh = true }
                            if !dv && (l[base + xx - k * W] <= t || l[base + xx + k * W] <= t) { dv = true }
                            k += 1
                        }
                        return dh && dv
                    }
                    let ti = (yy >> 4) * b.tw + (xx >> 4)
                    if !neutral {
                        // Name candidate: a bright colored pixel with a strong outline (at most nameOutlineY) both
                        // horizontally and vertically. Without the color and outline conditions, sunlit gravel (bright
                        // grains and dark gaps) was joined into a "name", the box grew by up to 12 tiles, and those
                        // ground pixels were replaced with the previous frame
                        if checkOutline && outlined(noy) { nameTile[ti] += 1 }
                        continue
                    }
                    // Letter strokes have an outline both horizontally and vertically. Checking one direction only
                    // took the edge between a letterbox bar and a bright picture for text, and most in-between
                    // frames of a cutscene without any subtitle got "repaired".
                    if checkOutline && !outlined(oy) { continue }
                    core[yy * bw + xx] = 1
                    tile[ti] += 1
                }
            }
        }
        return TextMap(x0: b.x0, y0: b.y0, tw: b.tw, th: b.th, luma: luma, core: core, tile: tile, nameTile: nameTile)
    }

    /// Text tiles (at least tileMin pixels, with at least rowTilesMin text tiles in the same tile row)
    private func textTiles(_ t: TextMap) -> [Bool] {
        var out = [Bool](repeating: false, count: t.tw * t.th)
        for ry in 0..<t.th {
            var n = 0
            for rx in 0..<t.tw where t.tile[ry * t.tw + rx] >= options.tileMin { n += 1 }
            guard n >= options.rowTilesMin else { continue }
            for rx in 0..<t.tw where t.tile[ry * t.tw + rx] >= options.tileMin { out[ry * t.tw + rx] = true }
        }
        return out
    }

    private func fixSubtitle(_ pp: Planes, _ mp: Planes, _ pt: TextMap, _ ct: TextMap, _ rep: inout Report) {
        let tw = pt.tw, th = pt.th, bw = pt.width, bh = pt.height
        let tp = textTiles(pt), tc = textTiles(ct)
        var any = [Bool](repeating: false, count: tw * th)
        var nText = 0, changed = 0
        let low = Int32(max(1, options.tileMin / 3))
        for i in 0..<any.count {
            any[i] = tp[i] || tc[i]
            if any[i] { nText += 1 }
            if (tp[i] && ct.tile[i] <= low) || (tc[i] && pt.tile[i] <= low) { changed += 1 }
        }
        rep.textTiles = nText
        rep.changed = changed
        guard nText > 0 else { return }
        // Text tiles plus one tile around them (the area to repair, and where shifted fragments are searched)
        var near = [Bool](repeating: false, count: tw * th)
        for ry in 0..<th {
            for rx in 0..<tw where any[ry * tw + rx] {
                for ey in -1...1 {
                    for ex in -1...1 {
                        let yy = ry + ey, xx = rx + ex
                        if yy >= 0 && yy < th && xx >= 0 && xx < tw { near[yy * tw + xx] = true }
                    }
                }
            }
        }
        // (a) Per tile: did static text get darker in the in-between frame, did fragments appear that exist only there
        guard let mt = textMap(mp) else { return }
        var tStatic = [Int32](repeating: 0, count: tw * th)
        var tDark = [Int32](repeating: 0, count: tw * th)
        var tGhost = [Int32](repeating: 0, count: tw * th)
        var nCore = 0
        let drop = options.tileDarkDrop
        func coreNear(_ t: TextMap, _ xx: Int, _ yy: Int) -> Bool {
            for ey in max(0, yy - 1)...min(bh - 1, yy + 1) {
                for ex in max(0, xx - 1)...min(bw - 1, xx + 1) where t.core[ey * bw + ex] != 0 { return true }
            }
            return false
        }
        for yy in 0..<bh {
            let ry = yy >> 4
            for xx in 0..<bw {
                let ti = ry * tw + (xx >> 4)
                guard near[ti] else { continue }
                let i = yy * bw + xx
                let a = Int(pt.luma[i]), b = Int(ct.luma[i]), mv = Int(mt.luma[i])
                let ca = pt.core[i] != 0, cc = ct.core[i] != 0
                if ca || cc { nCore += 1 }
                if ca && cc && abs(a - b) <= 12 {
                    tStatic[ti] += 1
                    if mv <= a - drop { tDark[ti] += 1 }
                } else if mt.core[i] != 0 && !coreNear(pt, xx, yy) && !coreNear(ct, xx, yy) {
                    tGhost[ti] += 1
                }
            }
        }
        var bad = [Bool](repeating: false, count: tw * th)
        var nStatic = 0, nDark = 0, nGhost = 0, nDamaged = 0, nGhostTiles = 0
        for i in 0..<bad.count {
            nStatic += Int(tStatic[i]); nDark += Int(tDark[i]); nGhost += Int(tGhost[i])
            if tStatic[i] >= options.tileStaticMin && Double(tDark[i]) >= options.tileDamageFrac * Double(tStatic[i]) {
                bad[i] = true
                nDamaged += 1
            }
            if tGhost[i] >= options.tileGhostMin {
                if !bad[i] { nGhostTiles += 1 }
                bad[i] = true
            }
        }
        rep.staticText = nStatic
        rep.darkFrac = nStatic > 0 ? Double(nDark) / Double(nStatic) : 0
        rep.ghostFrac = Double(nGhost) / Double(max(nCore, 1))
        rep.damagedTiles = nDamaged
        rep.ghostTiles = nGhostTiles
        let switched = changed >= options.changedTiles
        guard nDamaged + nGhostTiles > 0 || switched else { return }
        rep.note = [nDamaged > 0 ? "smear" : nil, nGhostTiles > 0 ? "ghost" : nil, switched ? "changed" : nil].compactMap { $0 }.joined(separator: "+")
        // Area to replace: when the subtitle changed, all text tiles plus one tile around them (near); otherwise only the
        // damaged tiles plus one tile around them (touches less background). Weights are interpolated linearly between
        // tile centers so the edges blend smoothly.
        var wt = [Float](repeating: 0, count: tw * th)
        var replaced = 0
        for ry in 0..<th {
            for rx in 0..<tw {
                var on = switched && near[ry * tw + rx]
                if !on {
                    for ey in -1...1 where !on {
                        for ex in -1...1 {
                            let yy = ry + ey, xx = rx + ex
                            if yy >= 0 && yy < th && xx >= 0 && xx < tw && bad[yy * tw + xx] { on = true; break }
                        }
                    }
                }
                if on { wt[ry * tw + rx] = 1; replaced += 1 }
            }
        }
        rep.replaced = replaced
        rep.action = .subtitle
        // Per-pixel weight (band coordinates; at a tile center the weight is that tile's value)
        var kx = [Int](repeating: 0, count: bw), ax = [Float](repeating: 0, count: bw)
        for xx in 0..<bw {
            let g = (Float(xx) + 0.5) / 16 - 0.5
            let f = floor(g)
            kx[xx] = Int(f)
            ax[xx] = g - f
        }
        func at(_ x: Int, _ y: Int) -> Float { wt[min(th - 1, max(0, y)) * tw + min(tw - 1, max(0, x))] }
        func weight(_ xx: Int, _ fy: Float) -> Float {
            let gy = fy / 16 - 0.5
            let y0 = Int(floor(gy)), ay = gy - floor(gy)
            let x0 = kx[xx], a = ax[xx]
            let top = at(x0, y0) * (1 - a) + at(x0 + 1, y0) * a
            let bot = at(x0, y0 + 1) * (1 - a) + at(x0 + 1, y0 + 1) * a
            return top * (1 - ay) + bot * ay
        }
        switch mp.kind {
        case .yuv420:
            for yy in 0..<bh {
                let y = pt.y0 + yy
                let prow = pp.y + y * pp.yBPR, mrow = mp.y + y * mp.yBPR
                for xx in 0..<bw {
                    let k = weight(xx, Float(yy) + 0.5)
                    if k <= 0.001 { continue }
                    let x = pt.x0 + xx
                    let mv = Float(mrow[x]), a = Float(prow[x])
                    mrow[x] = UInt8(clamping: Int((mv + (a - mv) * k).rounded()))
                }
            }
            // Chroma plane (half size in both directions, Cb and Cr interleaved)
            for cy in 0..<(bh >> 1) {
                let y = (pt.y0 >> 1) + cy
                let prow = pp.c + y * pp.cBPR, mrow = mp.c + y * mp.cBPR
                for cx in 0..<(bw >> 1) {
                    let k = weight(cx * 2, Float(cy * 2) + 1)
                    if k <= 0.001 { continue }
                    let x = ((pt.x0 >> 1) + cx) * 2
                    for j in 0..<2 {
                        let mv = Float(mrow[x + j]), a = Float(prow[x + j])
                        mrow[x + j] = UInt8(clamping: Int((mv + (a - mv) * k).rounded()))
                    }
                }
            }
        case .rgbaHalf:
            for yy in 0..<bh {
                let y = pt.y0 + yy
                let prow = UnsafeMutableRawPointer(pp.y + y * pp.yBPR).assumingMemoryBound(to: Float16.self)
                let mrow = UnsafeMutableRawPointer(mp.y + y * mp.yBPR).assumingMemoryBound(to: Float16.self)
                for xx in 0..<bw {
                    let k = weight(xx, Float(yy) + 0.5)
                    if k <= 0.001 { continue }
                    let i = (pt.x0 + xx) * 4
                    for j in 0..<3 {
                        let mv = Float(mrow[i + j]), a = Float(prow[i + j])
                        mrow[i + j] = Float16(mv + (a - mv) * k)
                    }
                }
            }
        }
    }

    // MARK: - Pixel method

    /// GPU work (made on first use). nil on a Mac where it cannot be made → only scene cuts are repaired
    private lazy var gpu: StaticFixGPU? = StaticFixGPU()
    /// Pixel method: the previous and next real frames of the last call (to find the frame before the previous one)
    private var lastPair: (p: CVPixelBuffer, c: CVPixelBuffer)?
    /// Moving text rows found in the last call and that call's next real frame (used as shift candidates when it is this
    /// call's previous frame)
    private var lastTexts: (c: CVPixelBuffer?, texts: [StaticFixGPU.Marker]) = (nil, [])

    /// Result of the pixel method's checks (decided from the two real frames alone, without the in-between frame).
    /// planPixel → applyPixel
    public struct PixelPlan: @unchecked Sendable {
        fileprivate var rep = Report()
        /// The real frame before the previous one (the previous frame of the last call). During a pan, static pixels are
        /// confirmed over three frames
        fileprivate var pp: CVPixelBuffer?
        fileprivate var prm = StaticFixGPU.Params()
        fileprivate var cut = false
        fileprivate var go = false
        fileprivate var w = 0, h = 0
        fileprivate var fmt: OSType = 0
        fileprivate var markers: [StaticFixGPU.Marker] = []
        /// Moving text rows (previous-frame box and shift)
        fileprivate var texts: [StaticFixGPU.Marker] = []
        /// Top and bottom edge band motion: top band segments, then bottom band segments
        fileprivate var edges: [StaticFixGPU.EdgeSeg] = []
        /// Measurements of the CPU checks only (the GPU's px_* fields are 0)
        public var report: Report { rep }
    }

    private func fixPixel(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer) -> (output: CVPixelBuffer, report: Report) {
        applyPixel(planPixel(previous: p, current: c), previous: p, current: c, mid: m)
    }

    /// Pixel method, CPU checks (scene cut, pan, subtitle change, moving text rows and markers). They need no in-between
    /// frame, so an app can run them while the interpolation runs (the CPU is idle while it waits).
    /// Do not call the same MidFixer twice at once (it keeps the previous frame's data)
    public func planPixel(previous p: CVPixelBuffer, current c: CVPixelBuffer) -> PixelPlan {
        var plan = PixelPlan()
        // If the last call's next frame is this call's previous frame, the last call's previous frame is the one before
        if let lc = lastPair?.c, lc === p { plan.pp = lastPair?.p }
        lastPair = (p, c)
        guard options.sceneCut || options.subtitle else { return plan }
        let w = CVPixelBufferGetWidth(c), h = CVPixelBufferGetHeight(c)
        let fmt = CVPixelBufferGetPixelFormatType(c)
        guard CVPixelBufferGetWidth(p) == w, CVPixelBufferGetHeight(p) == h, w >= 64, h >= 64,
              CVPixelBufferGetPixelFormatType(p) == fmt else {
            plan.rep.note = "size or format differs"
            return plan
        }
        plan.w = w
        plan.h = h
        plan.fmt = fmt
        var rep = Report()
        var prm = options.pixel
        var cut = false
        var markers: [StaticFixGPU.Marker] = []
        var texts: [StaticFixGPU.Marker] = []
        var edges: [StaticFixGPU.EdgeSeg] = []
        let t0 = CFAbsoluteTimeGetCurrent()
        let ok: Bool? = Self.withPlanes(p, write: false) { pp in
            Self.withPlanes(c, write: false) { cp in
                let pInfo = frameInfo(p, pp, keepAsCurrent: false)
                let cInfo = frameInfo(c, cp, keepAsCurrent: true)
                rep.infoMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
                if options.sceneCut, judgeCut(pInfo.thumb, cInfo.thumb, nil, &rep) {
                    cut = true
                    return true
                }
                guard options.subtitle else { return true }
                prm.kind = pp.kind == .yuv420 ? 0 : 1
                if options.edgeFill, pp.kind == .yuv420, let ps = pInfo.small, let cs = cInfo.small {
                    edges = edgeMotion(ps, cs, pp, cp)
                    prm.edgeSegW = Int32(options.edgeSegW)
                    let half = edges.count / 2
                    rep.edgeTop = edges.prefix(half).map { (abs(Int($0.dy)) + 1) / 2 }.max() ?? 0
                    rep.edgeBot = (edges.suffix(half).map { (abs(Int($0.dy)) + 1) / 2 }.max() ?? 0) + 2
                }
                prm.txY = Int32(options.txY)
                prm.txOutY = Int32(options.txOutY)
                if let ps = pInfo.small, let cs = cInfo.small {
                    let s0 = CFAbsoluteTimeGetCurrent()
                    estimateShift(ps, cs, pp, cp, &rep)
                    rep.shiftMS = (CFAbsoluteTimeGetCurrent() - s0) * 1000
                    if rep.translated {
                        let ax = Int((Double(rep.tdx) / 2).rounded()), ay = Int((Double(rep.tdy) / 2).rounded())
                        prm.useT = 1
                        prm.ax = Int32(ax); prm.ay = Int32(ay)
                        prm.bx = Int32(rep.tdx - ax); prm.by = Int32(rep.tdy - ay)
                    }
                }
                // Subtitle change: not during a pan (map pan), where map text and lines moving through the band look like a
                // changed subtitle. Also not when a frame that failed only the region check (transRegionMin) still moved
                // a lot (switchSkipShift pixels or more) as one piece: such map-pan frames (25 to 37 pixels) fell through
                // to the subtitle change and place names and coastlines were doubled. Blocking small shifts as well
                // dropped the subtitle repair while walking (2 pixels), and disappearing subtitles were left half erased
                let panLike = max(abs(rep.tdx), abs(rep.tdy)) >= max(options.transMinShift, options.switchSkipShift)
                    && rep.tacc >= options.transAccept
                // Moving text rows: prompt text attached to an object that moves across the screen with it. During a map
                // pan (the whole picture moves) the pan handles it
                if options.textMoves, !rep.translated, let pl = pInfo.txt, let cl = cInfo.txt, pl.w == cl.w, pl.h == cl.h {
                    let x0 = CFAbsoluteTimeGetCurrent()
                    let prev = lastTexts.c === p ? lastTexts.texts : []
                    texts = pairTexts(pl, cl, pp, cp, prev: prev, &rep)
                    rep.txMS = (CFAbsoluteTimeGetCurrent() - x0) * 1000
                }
                if options.subtitleSwitch, !rep.translated && !panLike, let pt = pInfo.text, let ct = cInfo.text {
                    switchBox(pt, ct, &prm, &rep, skip: texts, planes: (pp, cp),
                              smalls: pInfo.small.flatMap { a in cInfo.small.map { (a, $0) } })
                }
                if options.markers, let pt = pInfo.teal, let ct = cInfo.teal, pt.w == ct.w, pt.h == ct.h {
                    let m0 = CFAbsoluteTimeGetCurrent()
                    markers = pairMarkers(pt, ct)
                    // A marker overlapping a moving text row (a cyan icon in a prompt) is drawn with the row's shift.
                    // Measured separately at half size it was 1 pixel off, and the white letters around the marker could
                    // be drawn twice, once with the row and once with the marker
                    for i in markers.indices {
                        let m = markers[i]
                        if let t = texts.first(where: { $0.x0 < m.x1 && m.x0 < $0.x1 && $0.y0 < m.y1 && m.y0 < $0.y1 }) {
                            markers[i].dx = t.dx; markers[i].dy = t.dy; markers[i].ax = t.ax; markers[i].ay = t.ay
                        }
                    }
                    rep.mk = markers.count
                    if Self.markerLog {
                        let t = markers.map { "(\($0.x0),\($0.y0),\($0.x1),\($0.y1) d=\($0.dx),\($0.dy))" }.joined(separator: " ")
                        FileHandle.standardError.write("mk \(t)\n".data(using: .utf8)!)
                    }
                    rep.mkMS = (CFAbsoluteTimeGetCurrent() - m0) * 1000
                }
                return true
            } ?? false
        }
        rep.cpuMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        plan.rep = rep
        plan.prm = prm
        plan.markers = markers
        plan.texts = texts
        plan.edges = edges
        lastTexts = (c, texts)
        if cut {
            plan.cut = true
        } else if ok != true {
            plan.rep.note = "unsupported format (\(fourCC(fmt)))"
        } else {
            plan.go = options.subtitle
        }
        return plan
    }

    /// Pixel method, GPU repair: the previous real frame at a cut, otherwise M repaired in place
    public func applyPixel(_ plan: PixelPlan, previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer) -> (output: CVPixelBuffer, report: Report) {
        var rep = plan.rep
        if plan.cut {
            rep.action = .cut
            return (p, rep)
        }
        guard plan.go else { return (m, rep) }
        if rep.translated && options.translationRepeat {
            rep.action = .pixel
            rep.note = "pan→previous frame"
            return (p, rep)
        }
        guard CVPixelBufferGetWidth(m) == plan.w, CVPixelBufferGetHeight(m) == plan.h, CVPixelBufferGetPixelFormatType(m) == plan.fmt else {
            rep.note = "size or format differs"
            return (m, rep)
        }
        let t1 = CFAbsoluteTimeGetCurrent()
        guard let gpu, let n = gpu.run(previous: p, current: c, mid: m, params: plan.prm, beforePrevious: plan.pp,
                                       markers: plan.markers, texts: plan.texts, edges: plan.edges) else {
            rep.note = "GPU failed"
            return (m, rep)
        }
        rep.gpuMS = (CFAbsoluteTimeGetCurrent() - t1) * 1000
        rep.pxBig = n.big
        rep.kernelMS = n.kernelMS
        rep.pxStatic = n.stat
        rep.pxTrans = n.trans
        rep.pxSwitch = n.sw
        rep.pxTotal = n.total
        rep.pxMark = n.mark
        rep.pxText = n.text
        rep.repTried = n.repTried
        rep.repMoving = n.repMoving
        rep.pxEdge = n.edge
        if n.big >= options.pixelMinChanged || (rep.switched && n.sw > 0) || n.mark >= 30 || n.text >= 30 {
            rep.action = .pixel
            rep.note = [n.stat > 0 ? "static" : nil, rep.translated ? "pan" : nil, rep.switched ? "changed" : nil, n.mark >= 30 ? "marker" : nil,
                        n.text >= 30 ? "text-move" : nil]
                .compactMap { $0 }.joined(separator: "+")
        }
        return (m, rep)
    }

    // MARK: - Top and bottom edge band motion

    /// Motion of the top and bottom edge bands per edgeSegW-pixel-wide segment (P → C, full size): top band segments,
    /// then bottom band segments. The bands are 32 to 64 pixels in from the edge. Like the pan search (estimateShift),
    /// only points that changed between the frames and have texture (luma difference above 6 and gradient above 16 at
    /// quarter size) are compared: static subtitles and HUD and flat ground tell nothing about the motion (so static text
    /// and noise do not pull it). Each point is compared both from P to C (P(x) ↔ C(x+d)) and from C to P
    /// (C(x) ↔ P(x-d)), pairs that fall outside the picture are left out, and the choice is made on the value per point
    /// (so motion that leaves or enters across the edge is still measured from one side). At 1/8 size ±edgeRange/8 is
    /// searched from the center outward (a tie keeps the smaller motion), then refined by ±2 at 1/4 and full size. A
    /// segment with fewer than edgeMinPoints changed textured points takes the median motion of the other segments of the
    /// same band (0 if there are none)
    private func edgeMotion(_ ps: Small, _ cs: Small, _ pp: Planes, _ cp: Planes) -> [StaticFixGPU.EdgeSeg] {
        let w4 = ps.w, h4 = ps.h
        let r8 = max(1, options.edgeRange / 8)
        let sw4 = max(8, options.edgeSegW / 4)
        guard pp.kind == .yuv420, cp.kind == .yuv420, cs.w == w4, cs.h == h4, h4 >= 4 * (10 + r8), w4 >= sw4 else { return [] }
        let w8 = w4 / 2, h8 = h4 / 2, nSeg = (w4 + sw4 - 1) / sw4
        let W = pp.w, H = pp.h
        var ring8: [(Int, Int)] = [(0, 0)]
        for ring in 1...r8 {
            for dy in -ring...ring {
                for dx in -ring...ring where max(abs(dx), abs(dy)) == ring { ring8.append((dx, dy)) }
            }
        }
        // 1/8 size (sums of 2x2 at quarter size)
        var p8 = [UInt16](repeating: 0, count: w8 * h8), c8 = p8
        ps.v.withUnsafeBufferPointer { pv in
            cs.v.withUnsafeBufferPointer { cv in
                for y in 0..<h8 {
                    for x in 0..<w8 {
                        let i = y * 2 * w4 + x * 2
                        p8[y * w8 + x] = UInt16(pv[i]) + UInt16(pv[i + 1]) + UInt16(pv[i + w4]) + UInt16(pv[i + w4 + 1])
                        c8[y * w8 + x] = UInt16(cv[i]) + UInt16(cv[i + 1]) + UInt16(cv[i + w4]) + UInt16(cv[i + w4 + 1])
                    }
                }
            }
        }
        // Difference per point (x1024). Pairs outside the picture are left out; nil when there is no pair at all
        func perPoint(_ sum: Int, _ n: Int) -> Int? { n > 0 ? sum * 1024 / n : nil }
        var found: [(Int, Int)?] = []
        found.reserveCapacity(nSeg * 2)
        ps.v.withUnsafeBufferPointer { pv in
            cs.v.withUnsafeBufferPointer { cv in
                for edge in 0..<2 {
                    let by4 = edge == 0 ? 8 : h4 - 16  // 8 rows at quarter size = 32 to 64 pixels in from the edge at full size
                    for sgi in 0..<nSeg {
                        let bx4 = max(1, sgi * sw4), ex4 = min(w4 - 1, sgi * sw4 + sw4)
                        var pts: [(Int, Int)] = []
                        for y in by4..<(by4 + 8) {
                            for x in bx4..<ex4 {
                                let i = y * w4 + x
                                guard abs(Int(cv[i]) - Int(pv[i])) > 6 else { continue }
                                let g = abs(Int(cv[i + 1]) - Int(cv[i - 1])) + abs(Int(cv[i + w4]) - Int(cv[i - w4]))
                                if g > 16 { pts.append((x, y)) }
                            }
                        }
                        guard pts.count >= options.edgeMinPoints else { found.append(nil); continue }
                        // When there are many, only edgeMaxPoints spread evenly (on a road where the whole band is changed
                        // textured points, each segment had 256 points and it took over 2 ms per in-between frame)
                        if pts.count > options.edgeMaxPoints {
                            let step = Double(pts.count) / Double(options.edgeMaxPoints)
                            pts = (0..<options.edgeMaxPoints).map { pts[Int(Double($0) * step)] }
                        }
                        // 1/8
                        var best = Int.max, d8 = (0, 0)
                        for (dx, dy) in ring8 {
                            var sum = 0, n = 0
                            for (x, y) in pts {
                                let x8 = x / 2, y8 = y / 2
                                let i = y8 * w8 + x8
                                let fx = x8 + dx, fy = y8 + dy
                                if fx >= 0, fx < w8, fy >= 0, fy < h8 { let d = Int(p8[i]) - Int(c8[fy * w8 + fx]); sum += d < 0 ? -d : d; n += 1 }
                                let bx = x8 - dx, by = y8 - dy
                                if bx >= 0, bx < w8, by >= 0, by < h8 { let d = Int(c8[i]) - Int(p8[by * w8 + bx]); sum += d < 0 ? -d : d; n += 1 }
                            }
                            if let v = perPoint(sum, n), v < best { best = v; d8 = (dx, dy) }
                        }
                        // 1/4: ±2
                        var d4 = (d8.0 * 2, d8.1 * 2), best4 = Int.max
                        let c4 = d4
                        for ry in -2...2 {
                            for rx in -2...2 {
                                let dx = c4.0 + rx, dy = c4.1 + ry
                                var sum = 0, n = 0
                                for (x, y) in pts {
                                    let i = y * w4 + x
                                    let fx = x + dx, fy = y + dy
                                    if fx >= 0, fx < w4, fy >= 0, fy < h4 { let d = Int(pv[i]) - Int(cv[fy * w4 + fx]); sum += d < 0 ? -d : d; n += 1 }
                                    let bx = x - dx, by = y - dy
                                    if bx >= 0, bx < w4, by >= 0, by < h4 { let d = Int(cv[i]) - Int(pv[by * w4 + bx]); sum += d < 0 ? -d : d; n += 1 }
                                }
                                if let v = perPoint(sum, n), v < best4 || (v == best4 && abs(dx) + abs(dy) < abs(d4.0) + abs(d4.1)) {
                                    best4 = v; d4 = (dx, dy)
                                }
                            }
                        }
                        // Full size: ±2 (the point is (1,1) inside its 4x4 cell)
                        var df = (d4.0 * 4, d4.1 * 4), bestF = Int.max
                        let cf = df
                        for ry in -2...2 {
                            for rx in -2...2 {
                                let dx = cf.0 + rx, dy = cf.1 + ry
                                var sum = 0, n = 0
                                for (x, y) in pts {
                                    let px = x * 4 + 1, py = y * 4 + 1
                                    let fx = px + dx, fy = py + dy
                                    if fx >= 0, fx < W, fy >= 0, fy < H {
                                        let d = Int(pp.y[py * pp.yBPR + px]) - Int(cp.y[fy * cp.yBPR + fx]); sum += d < 0 ? -d : d; n += 1
                                    }
                                    let bx = px - dx, by = py - dy
                                    if bx >= 0, bx < W, by >= 0, by < H {
                                        let d = Int(cp.y[py * cp.yBPR + px]) - Int(pp.y[by * pp.yBPR + bx]); sum += d < 0 ? -d : d; n += 1
                                    }
                                }
                                if let v = perPoint(sum, n), v < bestF || (v == bestF && abs(dx) + abs(dy) < abs(df.0) + abs(df.1)) {
                                    bestF = v; df = (dx, dy)
                                }
                            }
                        }
                        found.append(df)
                    }
                }
            }
        }
        // Segments with too few points: the median motion of the other segments of the same band (0 if there are none)
        var out: [StaticFixGPU.EdgeSeg] = []
        out.reserveCapacity(nSeg * 2)
        for edge in 0..<2 {
            let seg = found[(edge * nSeg)..<(edge * nSeg + nSeg)]
            let xs = seg.compactMap { $0?.0 }.sorted(), ys = seg.compactMap { $0?.1 }.sorted()
            let fill = xs.isEmpty ? (0, 0) : (xs[xs.count / 2], ys[ys.count / 2])
            for f in seg { let d = f ?? fill; out.append(StaticFixGPU.EdgeSeg(dx: d.0, dy: d.1)) }
        }
        if Self.edgeLog {
            let t = found.enumerated().map { i, f in (i == nSeg ? "| " : "") + (f.map { "\($0.0),\($0.1)" } ?? "*") }.joined(separator: " ")
            FileHandle.standardError.write("edge \(t)\n".data(using: .utf8)!)
        }
        return out
    }

    // MARK: - Moving markers (cyan blobs)

    /// Half-size cyan pixels (luma from even rows and columns, chroma plane as is) and blobs joined through 8-pixel
    /// (4 half-size pixel) cells
    private func tealMap(_ p: Planes) -> TealMap {
        let hw = p.w / 2, hh = p.h / 2
        let cs = 4
        let gw = (hw + cs - 1) / cs, gh = (hh + cs - 1) / cs
        var bits = [UInt8](repeating: 0, count: hw * hh)
        var cnt = [Int](repeating: 0, count: gw * gh)
        var sx = [Int](repeating: 0, count: gw * gh), sy = [Int](repeating: 0, count: gw * gh)
        let ty = UInt8(clamping: Int(options.pixel.tealY))
        let tcr = UInt8(clamping: Int(options.pixel.tealCr)), tcb = UInt8(clamping: Int(options.pixel.tealCb))
        let mx1 = Int(Double(hw) * options.markerMiniX1), my0 = Int(Double(hh) * options.markerMiniY0)
        bits.withUnsafeMutableBufferPointer { b in
            cnt.withUnsafeMutableBufferPointer { cn in
                sx.withUnsafeMutableBufferPointer { sxp in
                    sy.withUnsafeMutableBufferPointer { syp in
                        for y in 0..<hh {
                            let yr = p.y + 2 * y * p.yBPR
                            let cr = p.c + y * p.cBPR
                            let xs = y >= my0 ? mx1 : 0
                            for x in xs..<hw where yr[2 * x] >= ty {
                                let cb = cr[2 * x], crv = cr[2 * x + 1]
                                if crv > tcr || cb < tcb { continue }
                                b[y * hw + x] = 1
                                let ci = (y / cs) * gw + x / cs
                                cn[ci] += 1
                                sxp[ci] += x
                                syp[ci] += y
                            }
                        }
                    }
                }
            }
        }
        var groups: [TealGroup] = []
        var seen = [Bool](repeating: false, count: gw * gh)
        var stack: [Int] = []
        let minN = max(3, options.markerMinPx / 4), maxB = options.markerMaxBox / 2
        for i in 0..<(gw * gh) where cnt[i] > 0 && !seen[i] {
            seen[i] = true
            stack.append(i)
            var n = 0, ax = 0, ay = 0
            var gx0 = Int.max, gy0 = Int.max, gx1 = -1, gy1 = -1
            while let c = stack.popLast() {
                let cx = c % gw, cy = c / gw
                n += cnt[c]; ax += sx[c]; ay += sy[c]
                gx0 = min(gx0, cx); gx1 = max(gx1, cx); gy0 = min(gy0, cy); gy1 = max(gy1, cy)
                for dy in -1...1 {
                    let yy = cy + dy
                    guard yy >= 0, yy < gh else { continue }
                    for dx in -1...1 {
                        let xx = cx + dx
                        guard xx >= 0, xx < gw else { continue }
                        let j = yy * gw + xx
                        if cnt[j] > 0 && !seen[j] { seen[j] = true; stack.append(j) }
                    }
                }
            }
            let x0 = gx0 * cs, y0 = gy0 * cs, x1 = min(hw, (gx1 + 1) * cs), y1 = min(hh, (gy1 + 1) * cs)
            guard n >= minN, x1 - x0 <= maxB, y1 - y0 <= maxB else { continue }
            groups.append(TealGroup(x0: x0, y0: y0, x1: x1, y1: y1, n: n, cx: Double(ax) / Double(n), cy: Double(ay) / Double(n)))
        }
        return TealMap(w: hw, h: hh, bits: bits, groups: groups)
    }

    /// FG_MK_LOG=1 writes the paired marker boxes and shifts of every in-between frame to standard error (for testing)
    static let markerLog = ProcessInfo.processInfo.environment["FG_MK_LOG"] != nil
    /// FG_TX_LOG=1 writes the text row blobs and pairing values of every in-between frame to standard error (for testing)
    static let textLog = ProcessInfo.processInfo.environment["FG_TX_LOG"] != nil
    /// FG_EDGE_LOG=1 writes the per-segment motion of the top and bottom edge bands of every in-between frame to standard
    /// error (segments that took the median for too few points show as *) (for testing)
    static let edgeLog = ProcessInfo.processInfo.environment["FG_EDGE_LOG"] != nil

    /// Pairs the cyan blobs of the two frames → markers for the GPU (full size)
    private func pairMarkers(_ pt: TealMap, _ ct: TealMap) -> [StaticFixGPU.Marker] {
        let w = pt.w, h = pt.h
        let r = Double(options.markerRange) / 2
        var out: [(n: Int, m: StaticFixGPU.Marker)] = []
        pt.bits.withUnsafeBufferPointer { pb in
            ct.bits.withUnsafeBufferPointer { cb in
                for g in pt.groups {
                    var best = (iou: -1.0, dx: 0, dy: 0)
                    var second = 0.0
                    // In place first (within 2 half-size pixels, 4 pixels at full size): a marker that barely moved (a
                    // destination marker fixed to the screen) was paired with a symmetric piece 40 pixels away (the two
                    // halves of a bracket or arc), and a stray line was drawn inside the icon
                    var stay = (iou: -1.0, dx: 0, dy: 0)
                    for oy in -2...2 {
                        for ox in -2...2 {
                            var inter = 0, cn = 0
                            for y in g.y0..<g.y1 {
                                let yy = y + oy
                                guard yy >= 0, yy < h else { continue }
                                let rp = y * w, rc = yy * w
                                for x in g.x0..<g.x1 {
                                    let xx = x + ox
                                    guard xx >= 0, xx < w else { continue }
                                    let c = cb[rc + xx] != 0
                                    if c { cn += 1 }
                                    if c, pb[rp + x] != 0 { inter += 1 }
                                }
                            }
                            let iou = Double(inter) / Double(max(1, g.n + cn - inter))
                            if iou > stay.iou { stay = (iou, ox, oy) }
                        }
                    }
                    if stay.iou >= options.markerIoU {
                        best = stay
                    } else {
                        for c in ct.groups {
                            let ddx = c.cx - g.cx, ddy = c.cy - g.cy
                            guard ddx * ddx + ddy * ddy <= r * r else { continue }
                            let ratio = Double(c.n) / Double(g.n)
                            guard ratio >= 0.5, ratio <= 2 else { continue }
                            var cbest = (iou: -1.0, dx: 0, dy: 0)
                            for oy in -2...2 {
                                for ox in -2...2 {
                                    let dx = Int(ddx.rounded()) + ox, dy = Int(ddy.rounded()) + oy
                                    var inter = 0
                                    for y in g.y0..<g.y1 {
                                        let yy = y + dy
                                        guard yy >= 0, yy < h else { continue }
                                        let rp = y * w, rc = yy * w
                                        for x in g.x0..<g.x1 where pb[rp + x] != 0 {
                                            let xx = x + dx
                                            if xx >= 0, xx < w, cb[rc + xx] != 0 { inter += 1 }
                                        }
                                    }
                                    let iou = Double(inter) / Double(max(1, g.n + c.n - inter))
                                    if iou > cbest.iou { cbest = (iou, dx, dy) }
                                }
                            }
                            if cbest.iou > best.iou {
                                second = max(second, best.iou)
                                best = cbest
                            } else {
                                second = max(second, cbest.iou)
                            }
                        }
                    }
                    guard best.iou >= options.markerIoU, best.iou > options.markerUniq * second else { continue }
                    let bw = (g.x1 - g.x0) * 2, bh = (g.y1 - g.y0) * 2
                    let mx = Int(Double(bw) * options.markerMargin) + 4, my = Int(Double(bh) * options.markerMargin) + 4
                    let W = w * 2, H = h * 2
                    out.append((g.n, StaticFixGPU.Marker(x0: max(0, g.x0 * 2 - mx), y0: max(0, g.y0 * 2 - my),
                                                         x1: min(W, g.x1 * 2 + mx), y1: min(H, g.y1 * 2 + my),
                                                         dx: best.dx * 2, dy: best.dy * 2, ax: best.dx, ay: best.dy)))
                }
            }
        }
        // Overlapping boxes: with nearly the same shift (within 2 pixels) they become one marker, otherwise only the larger
        // blob's stays. One icon found as two blobs and drawn twice with different shifts got a line inside it
        var acc: [StaticFixGPU.Marker] = []
        for (_, m) in out.sorted(by: { $0.n > $1.n }) {
            if let i = acc.firstIndex(where: { $0.x0 < m.x1 && m.x0 < $0.x1 && $0.y0 < m.y1 && m.y0 < $0.y1 }) {
                let a = acc[i]
                if abs(a.dx - m.dx) <= 2, abs(a.dy - m.dy) <= 2 {
                    acc[i] = StaticFixGPU.Marker(x0: Int(min(a.x0, m.x0)), y0: Int(min(a.y0, m.y0)), x1: Int(max(a.x1, m.x1)), y1: Int(max(a.y1, m.y1)),
                                                 dx: Int(a.dx), dy: Int(a.dy), ax: Int(a.ax), ay: Int(a.ay))
                }
                continue
            }
            acc.append(m)
            if acc.count == StaticFixGPU.maxMarkers { break }
        }
        return acc
    }

    // MARK: - Moving text rows

    /// Half-size text pixels (bright, neutral, with dark pixels close on both sides horizontally or vertically) and row
    /// blobs joined through 8-pixel cells
    private func textLayer(_ p: Planes) -> TextLayer {
        let hw = p.w / 2, hh = p.h / 2
        var dark = [UInt8](repeating: 0, count: hw * hh)
        var bits = [UInt8](repeating: 0, count: hw * hh)
        let outY = UInt8(clamping: options.txOutY), ty = UInt8(clamping: options.txY), tc = options.txChroma
        let cs = 4
        let gw = (hw + cs - 1) / cs, gh = (hh + cs - 1) / cs
        var cnt = [Int32](repeating: 0, count: gw * gh)
        dark.withUnsafeMutableBufferPointer { d in
            bits.withUnsafeMutableBufferPointer { b in
                // In one read: dark pixels (darkest of 2x2 at most outY, so thin outlines are not missed) get d=1, bright
                // neutral candidates (brightest of 2x2 at least ty) get b=2
                for y in 0..<hh {
                    let r0 = p.y + 2 * y * p.yBPR, r1 = r0 + p.yBPR
                    let cr = p.c + y * p.cBPR
                    let row = y * hw
                    for x in 0..<hw {
                        let a0 = r0[2 * x], a1 = r0[2 * x + 1], a2 = r1[2 * x], a3 = r1[2 * x + 1]
                        if min(min(a0, a1), min(a2, a3)) <= outY { d[row + x] = 1 }
                        if max(max(a0, a1), max(a2, a3)) >= ty {
                            let cb = Int(cr[2 * x]) - 128, crv = Int(cr[2 * x + 1]) - 128
                            if cb <= tc && cb >= -tc && crv <= tc && crv >= -tc { b[row + x] = 2 }
                        }
                    }
                }
                cnt.withUnsafeMutableBufferPointer { cn in
                    for y in 0..<hh {
                        let row = y * hw
                        for x in 0..<hw where b[row + x] != 0 {
                            b[row + x] = 0
                            guard y >= 2, y < hh - 2, x >= 2, x < hw - 2 else { continue }
                            let i = row + x
                            // A letter stroke is a thin bright line, so it has a dark outline within 2 pixels on both sides
                            // (left and right, or above and below). With one side only, scene patterns such as a perforated
                            // white barrier or window frames were taken for text rows and moved around
                            let lr = (d[i - 1] | d[i - 2]) & (d[i + 1] | d[i + 2])
                            let ud = (d[i - hw] | d[i - 2 * hw]) & (d[i + hw] | d[i + 2 * hw])
                            if lr | ud == 0 { continue }
                            // 4 = vertical stroke (outline left and right), 8 = horizontal stroke (outline above and
                            // below). A blob needs both to count as text
                            b[i] = 1 | (lr != 0 ? 4 : 0) | (ud != 0 ? 8 : 0)
                            cn[(y / cs) * gw + x / cs] += 1
                        }
                    }
                }
            }
        }
        // Join cells: only cells with at least 2 pixels, across gaps of up to 3 cells horizontally and 1 vertically
        // (between letters and words)
        var label = [Int32](repeating: -1, count: gw * gh)
        var groups: [TxGroup] = []
        var stack: [Int] = []
        let maxW = options.txMaxW / 2, maxH = options.txMaxH / 2
        let minN = max(4, options.txMinPts)
        var gid: Int32 = 0
        for i0 in 0..<(gw * gh) where cnt[i0] >= 2 && label[i0] < 0 {
            label[i0] = gid
            stack.append(i0)
            var n = 0
            var gx0 = Int.max, gy0 = Int.max, gx1 = -1, gy1 = -1
            while let c = stack.popLast() {
                let cx = c % gw, cy = c / gw
                n += Int(cnt[c])
                gx0 = min(gx0, cx); gx1 = max(gx1, cx); gy0 = min(gy0, cy); gy1 = max(gy1, cy)
                for dy in -1...1 {
                    let yy = cy + dy
                    guard yy >= 0, yy < gh else { continue }
                    for dx in -3...3 {
                        let xx = cx + dx
                        guard xx >= 0, xx < gw else { continue }
                        let j = yy * gw + xx
                        if cnt[j] >= 2 && label[j] < 0 { label[j] = gid; stack.append(j) }
                    }
                }
            }
            let id = gid
            gid += 1
            let x0 = gx0 * cs, y0 = gy0 * cs, x1 = min(hw, (gx1 + 1) * cs), y1 = min(hh, (gy1 + 1) * cs)
            // Text rows are dense with text pixels (prompt rows 0.28, money display 0.37); scene patterns (shelves,
            // ceilings, gravel) measured 0.06 to 0.13.
            // Text rows are wide (an icon or a single letter is about square). Tall blobs (white pillars, poles) are left out
            guard n >= minN, x1 - x0 <= maxW, y1 - y0 <= maxH, y1 - y0 >= 4, Double(x1 - x0) >= 0.8 * Double(y1 - y0),
                  Double(n) >= options.txDensity * Double((x1 - x0) * (y1 - y0)) else { continue }
            // Collect the pixels (only those in this blob's cells), evenly thinned when there are many
            var pts: [Int32] = []
            pts.reserveCapacity(n)
            var sx = 0, sy = 0, nlr = 0, nud = 0
            for y in y0..<y1 {
                let lrow = (y / cs) * gw
                for x in x0..<x1 where bits[y * hw + x] != 0 && label[lrow + x / cs] == id {
                    let bv = bits[y * hw + x]
                    pts.append(Int32(y * hw + x))
                    sx += x; sy += y
                    if bv & 4 != 0 { nlr += 1 }
                    if bv & 8 != 0 { nud += 1 }
                }
            }
            guard pts.count >= minN else { continue }
            // Text mixes vertical and horizontal strokes (a prompt row: vertical-stroke pixels 0.64 to 0.67,
            // horizontal-stroke pixels 0.67 to 0.72). Railings and pipes (horizontal only) and pillars (vertical only)
            // were taken for text rows and left dotted patterns
            guard Double(nlr) >= options.txStrokeMix * Double(pts.count), Double(nud) >= options.txStrokeMix * Double(pts.count) else { continue }
            let cxm = Double(sx) / Double(pts.count), cym = Double(sy) / Double(pts.count)
            let total = pts.count
            if pts.count > 1500 {
                let step = Double(pts.count) / 1500
                pts = (0..<1500).map { pts[Int(Double($0) * step)] }
            }
            groups.append(TxGroup(x0: x0, y0: y0, x1: x1, y1: y1, n: total, cx: cxm, cy: cym, pts: pts))
        }
        groups.sort { $0.n > $1.n }
        if groups.count > 24 { groups.removeLast(groups.count - 24) }
        return TextLayer(w: hw, h: hh, bits: bits, groups: groups)
    }

    /// Pairs the text rows of the two frames → moving text rows for the GPU (previous-frame box, full-size shift).
    /// Static rows (shift below txMinShift) are not added
    private func pairTexts(_ pl: TextLayer, _ cl: TextLayer, _ pp: Planes, _ cp: Planes, prev: [StaticFixGPU.Marker],
                           _ rep: inout Report) -> [StaticFixGPU.Marker] {
        let w = pl.w, h = pl.h
        let R = options.txRange / 2
        rep.txGroups = pl.groups.count
        if Self.textLog {
            let gs = cl.groups.map { String(format: "(%d,%d,%d,%d n=%d)", $0.x0 * 2, $0.y0 * 2, $0.x1 * 2, $0.y1 * 2, $0.n) }.joined(separator: " ")
            FileHandle.standardError.write("tx --- C groups \(gs)\n".data(using: .utf8)!)
        }
        @inline(__always) func key(_ dx: Int, _ dy: Int) -> Int { (dx + 2048) * 4096 + (dy + 2048) }
        var out: [(n: Int, m: StaticFixGPU.Marker)] = []
        // Rows already accepted in this pair (half-size box and shift). A small blob (a single icon) often moves with the
        // large row next to it
        var found: [(x0: Int, y0: Int, x1: Int, y1: Int, dx: Int, dy: Int)] = []
        let W = pp.w, H = pp.h
        cl.bits.withUnsafeBufferPointer { cb in
            for g in pl.groups.prefix(12) {
                // Up to 250 points (half size)
                let step = max(1, g.pts.count / 250)
                var xs: [Int] = [], ys: [Int] = []
                for k in stride(from: 0, to: g.pts.count, by: step) {
                    let q = Int(g.pts[k])
                    xs.append(q % w); ys.append(q / w)
                }
                let np = xs.count
                // Previous-frame text pixels that land on a next-frame text pixel after the shift
                func score(_ ox: Int, _ oy: Int) -> Int {
                    var inter = 0
                    for k in 0..<np {
                        let x = xs[k] + ox, y = ys[k] + oy
                        if x >= 0, x < w, y >= 0, y < h, cb[y * w + x] != 0 { inter += 1 }
                    }
                    return inter
                }
                // In place first (±1 half-size pixel, within 3 pixels at full size): more than 85% matching means a static
                // row (subtitles, money display, names on a still map) → the static pixel repair handles it. On a map with
                // many place names, checking every candidate took up to 7 ms per frame
                var stay = 0
                for oy in -1...1 {
                    for ox in -1...1 { stay = max(stay, score(ox, oy)) }
                }
                if Double(stay) >= options.txStayBits * Double(np) { continue }
                // Candidate shifts: those aligning a next-frame blob's center, left end and right end (horizontally) ×
                // center, top and bottom (vertically). When an icon joins and leaves the row, the blob center jumps by tens
                // of pixels, so shifts aligning the ends are tried too. The shift found in the last pair (the same row
                // moving on) and no shift are added as well
                var bases: [Int] = [key(0, 0)]
                for c in cl.groups {
                    guard c.x1 + R > g.x0, c.x0 - R < g.x1, c.y1 + R > g.y0, c.y0 - R < g.y1 else { continue }
                    let ratio = Double(c.n) / Double(g.n)
                    guard ratio >= 0.3, ratio <= 3 else { continue }
                    let dxs = Set([Int((c.cx - g.cx).rounded()), c.x0 - g.x0, c.x1 - g.x1])
                    let dys = Set([Int((c.cy - g.cy).rounded()), c.y0 - g.y0, c.y1 - g.y1])
                    for dx in dxs where abs(dx) <= R {
                        for dy in dys where abs(dy) <= R { bases.append(key(dx, dy)) }
                    }
                }
                for t in prev {
                    // The last pair's box is at the last previous frame's position → in this previous frame (= the last
                    // next frame) it has moved by the shift
                    let x0 = Int(t.x0 + t.dx) / 2, x1 = Int(t.x1 + t.dx) / 2, y0 = Int(t.y0 + t.dy) / 2, y1 = Int(t.y1 + t.dy) / 2
                    if x0 < g.x1, g.x0 < x1, y0 < g.y1, g.y0 < y1 { bases.append(key(Int(t.dx) / 2, Int(t.dy) / 2)) }
                }
                // Shifts of nearby (within 64 points) rows already accepted
                var nbs: [Int] = []
                for f in found where f.x0 - 64 < g.x1 && g.x0 < f.x1 + 64 && f.y0 - 64 < g.y1 && g.y0 < f.y1 + 64 {
                    nbs.append(key(f.dx, f.dy))
                    bases.append(key(f.dx, f.dy))
                }
                var seen: [Int: Int] = [:]
                var best = (s: -1, dx: 0, dy: 0)
                for b in Set(bases) {
                    let bx = b / 4096 - 2048, by = b % 4096 - 2048
                    for oy in (by - 2)...(by + 2) {
                        for ox in (bx - 2)...(bx + 2) {
                            let k = key(ox, oy)
                            if seen[k] != nil { continue }
                            let s = score(ox, oy)
                            seen[k] = s
                            if s > best.s { best = (s, ox, oy) }
                        }
                    }
                }
                // Second candidate: the best shift more than 3 points (6 pixels at full size) away from the best one
                var second = 0
                for (k, s) in seen where s > second {
                    let ox = k / 4096 - 2048, oy = k % 4096 - 2048
                    if max(abs(ox - best.dx), abs(oy - best.dy)) > 3 { second = s }
                }
                var prec = Double(best.s) / Double(max(1, np)), sec = Double(second) / Double(max(1, np))
                // If a neighbouring row's shift (±1 point) matches more than 85% as well as the best shift, use it (the
                // icon blob at the left of a row alone got a wrong shift and was distorted)
                var nbBest = (s: -1, dx: 0, dy: 0)
                for b in nbs {
                    let bx = b / 4096 - 2048, by = b % 4096 - 2048
                    for oy in (by - 1)...(by + 1) {
                        for ox in (bx - 1)...(bx + 1) {
                            if let v = seen[key(ox, oy)], v > nbBest.s { nbBest = (v, ox, oy) }
                        }
                    }
                }
                if nbBest.s >= 0, Double(nbBest.s) / Double(max(1, np)) >= options.txIoU, Double(nbBest.s) >= 0.85 * Double(best.s) {
                    best = nbBest
                    prec = Double(best.s) / Double(max(1, np))
                    sec = 0
                }
                if Self.textLog {
                    FileHandle.standardError.write(String(format: "tx g(%d,%d,%d,%d n=%d) best=%.2f d=%d,%d second=%.2f cand=%d\n",
                                                          g.x0 * 2, g.y0 * 2, g.x1 * 2, g.y1 * 2, g.n, prec, best.dx * 2, best.dy * 2, sec,
                                                          seen.count).data(using: .utf8)!)
                }
                guard prec >= options.txIoU, prec > options.txUniq * sec else { continue }
                // Refine at full size: the shift with the smallest luma difference sum over the text pixels (each a 2x2
                // group of four), within ±2 around twice the half-size shift
                let fx0 = best.dx * 2, fy0 = best.dy * 2
                var bestSAD = Int.max, fdx = fx0, fdy = fy0
                let sstep = max(1, np / 200)
                for ey in -2...2 {
                    for ex in -2...2 {
                        let ddx = fx0 + ex, ddy = fy0 + ey
                        var sad = 0
                        for k in stride(from: 0, to: np, by: sstep) {
                            let x = xs[k] * 2, y = ys[k] * 2
                            for iy in 0...1 {
                                for ix in 0...1 {
                                    let xa = x + ix, ya = y + iy
                                    let xb = min(W - 1, max(0, xa + ddx)), yb = min(H - 1, max(0, ya + ddy))
                                    let d = Int(pp.luma(xa, ya)) - Int(cp.luma(xb, yb))
                                    sad += d < 0 ? -d : d
                                }
                            }
                        }
                        if sad < bestSAD { bestSAD = sad; fdx = ddx; fdy = ddy }
                    }
                }
                // Brightness change (next / previous, over the text pixels): a prompt fading in brightened by about 50
                // per frame, and comparing luma as is matched only 23% of the pixels, so the pair was dropped
                var sp = 0, sc = 0
                for k in stride(from: 0, to: np, by: sstep) {
                    let x = xs[k] * 2, y = ys[k] * 2
                    for iy in 0...1 {
                        for ix in 0...1 {
                            let xa = x + ix, ya = y + iy
                            let xb = min(W - 1, max(0, xa + fdx)), yb = min(H - 1, max(0, ya + fdy))
                            sp += Int(pp.luma(xa, ya)); sc += Int(cp.luma(xb, yb))
                        }
                    }
                }
                let gain = min(2.0, max(0.5, Double(sc) / Double(max(1, sp))))
                // Matches are counted on the letter body (bright pixels) only. Background shows through outlines and
                // shadows and changes when the background moves
                var hit = 0, tot = 0
                for k in stride(from: 0, to: np, by: sstep) {
                    let x = xs[k] * 2, y = ys[k] * 2
                    for iy in 0...1 {
                        for ix in 0...1 {
                            let xa = x + ix, ya = y + iy
                            let pv = pp.luma(xa, ya)
                            guard Int(pv) >= options.txY else { continue }
                            let xb = min(W - 1, max(0, xa + fdx)), yb = min(H - 1, max(0, ya + fdy))
                            tot += 1
                            if abs(gain * Double(pv) - Double(cp.luma(xb, yb))) <= Double(options.txMatch) { hit += 1 }
                        }
                    }
                }
                if Self.textLog {
                    FileHandle.standardError.write(String(format: "tx   refine d=%d,%d gain=%.2f match=%.2f\n", fdx, fdy, gain,
                                                          Double(hit) / Double(max(1, tot))).data(using: .utf8)!)
                }
                guard tot > 0, Double(hit) / Double(tot) >= options.txMatchFrac else { continue }
                // Static rows (subtitles, place names and the like) are handled by the static pixel repair
                guard max(abs(fdx), abs(fdy)) >= options.txMinShift else { continue }
                // A row inside the subtitle band that moved only up or down is a subtitle scrolling up one line (a new line
                // appears below), which the subtitle change handles. Drawn as moving text, the old line was drawn at the
                // halfway position but interpolation leftovers remained where the new line appears
                let gcx = Double(g.x0 + g.x1), gcy = Double(g.y0 + g.y1)  // center at full size
                if abs(fdx) <= 2, gcx >= options.bandX0 * Double(W), gcx <= options.bandX1 * Double(W),
                   gcy >= options.bandY0 * Double(H), gcy <= options.bandY1 * Double(H) { continue }
                // Static row check: compare the mean luma difference in place (nine shifts within 1 pixel horizontally and
                // vertically) and at the found shift, over two boxes.
                // (1) Text box (margin txMargin): is the text itself explained in place as well as by the shift (eStayOwn
                //     within txStayOwn times eMoveOwn)
                // (2) Drawing box (including the left extension txPadLeft): with the surroundings, does in place match
                //     better (eStay within txStayFrac times eMove)
                // When both hold, the row is treated as static and not added. The in-place check above only looks at the
                // half-size text pixel map; when small text (on a phone screen) jitters within 1 pixel, its text pixels
                // vary from frame to frame and stay below 85% even when still. Such rows were then paired with identical
                // rows repeated in a list (87 pixels apart), and the in-between frame got an extra copy of a row and its
                // badges, which flashed for one frame. The text is the same, but the pictures to the left differ per row,
                // so in place wins in (2). With (2) alone, a moving icon on a white background (one blob, the extension
                // nearly all background) was dropped too and distorted again → when the text itself moved, the shift wins
                // clearly in (1) and the row stays
                let mg = options.txMargin
                let bx0 = max(0, g.x0 * 2 - max(mg, options.txPadLeft)), by0 = max(0, g.y0 * 2 - mg)
                let bx1 = min(W, g.x1 * 2 + mg), by1 = min(H, g.y1 * 2 + mg)
                let ox0 = max(0, g.x0 * 2 - mg)
                var eMove = 0.0, eStay = [Double](repeating: 0, count: 9), ne = 0
                var oMove = 0.0, oStay = [Double](repeating: 0, count: 9), no = 0
                for y in stride(from: by0, to: by1, by: 2) {
                    for x in stride(from: bx0, to: bx1, by: 2) {
                        let gp = gain * Double(pp.luma(x, y))
                        let dm = abs(gp - Double(cp.luma(min(W - 1, max(0, x + fdx)), min(H - 1, max(0, y + fdy)))))
                        eMove += dm
                        let own = x >= ox0
                        if own { oMove += dm; no += 1 }
                        for j in 0..<9 {
                            let ds = abs(gp - Double(cp.luma(min(W - 1, max(0, x + j % 3 - 1)), min(H - 1, max(0, y + j / 3 - 1)))))
                            eStay[j] += ds
                            if own { oStay[j] += ds }
                        }
                        ne += 1
                    }
                }
                let em = eMove / Double(max(1, ne)), es = (eStay.min() ?? 0) / Double(max(1, ne))
                let om = oMove / Double(max(1, no)), os = (oStay.min() ?? 0) / Double(max(1, no))
                let stayed = os <= options.txStayOwn * om && es <= options.txStayFrac * em
                if Self.textLog {
                    FileHandle.standardError.write(String(format: "tx   %@ g(%d,%d,%d,%d) d=%d,%d match=%.2f own %.2f/%.2f=%.2f pad %.2f/%.2f=%.2f\n",
                                                          options.txStayCheck && stayed ? "stayreject" : "accept",
                                                          g.x0 * 2, g.y0 * 2, g.x1 * 2, g.y1 * 2, fdx, fdy,
                                                          Double(hit) / Double(tot), os, om, os / max(0.01, om), es, em, es / max(0.01, em)).data(using: .utf8)!)
                }
                if options.txStayCheck, stayed { continue }
                found.append((g.x0, g.y0, g.x1, g.y1, best.dx, best.dy))
                let ax = Int((Double(fdx) / 2).rounded()), ay = Int((Double(fdy) / 2).rounded())
                // Extend to the left to include button icons: they move with the text row but are not thin strokes, so they
                // are not text pixels. In the extension, too, the static repair is turned off only for pixels the shift
                // explains, and only pixels where the two moved frames agree are drawn
                out.append((g.n, StaticFixGPU.Marker(x0: bx0, y0: by0, x1: bx1, y1: by1,
                                                     dx: fdx, dy: fdy, ax: ax, ay: ay, g: Float(gain), ix0: max(0, g.x0 * 2 - mg))))
            }
        }
        // Overlapping boxes: merged when the shift is nearly the same (within 2 pixels), otherwise only the larger blob's
        // stays
        var acc: [StaticFixGPU.Marker] = []
        for (_, m) in out.sorted(by: { $0.n > $1.n }) {
            if let i = acc.firstIndex(where: { $0.x0 < m.x1 && m.x0 < $0.x1 && $0.y0 < m.y1 && m.y0 < $0.y1 }) {
                let a = acc[i]
                if abs(a.dx - m.dx) <= 2, abs(a.dy - m.dy) <= 2 {
                    acc[i] = StaticFixGPU.Marker(x0: Int(min(a.x0, m.x0)), y0: Int(min(a.y0, m.y0)), x1: Int(max(a.x1, m.x1)), y1: Int(max(a.y1, m.y1)),
                                                 dx: Int(a.dx), dy: Int(a.dy), ax: Int(a.ax), ay: Int(a.ay), g: a.g, ix0: Int(min(a.ix0, m.ix0)))
                }
                continue
            }
            acc.append(m)
            if acc.count == StaticFixGPU.maxTexts { break }
        }
        rep.tx = acc.count
        if let f = acc.first { rep.txDX = Int(f.dx); rep.txDY = Int(f.dy) }
        return acc
    }

    // MARK: - Whole-picture pan

    /// Quarter-size luma (mean of four points in each 4x4 cell)
    private static func small(_ p: Planes) -> Small {
        let w4 = p.w / 4, h4 = p.h / 4
        var v = [UInt8](repeating: 0, count: w4 * h4)
        v.withUnsafeMutableBufferPointer { o in
            for y in 0..<h4 {
                let yy = y * 4 + 1
                for x in 0..<w4 {
                    let xx = x * 4 + 1
                    let s = Int(p.luma(xx, yy)) + Int(p.luma(xx + 2, yy)) + Int(p.luma(xx, yy + 2)) + Int(p.luma(xx + 2, yy + 2))
                    o[y * w4 + x] = UInt8((s + 2) >> 2)
                }
            }
        }
        return Small(w: w4, h: h4, v: v)
    }

    /// Did most of the picture move as one piece (shift tdx, tdy from P to C)? Only moving textured points are used
    /// (static text and flat areas are left out); the shift is searched widely at 1/8 size, narrowly at 1/4 size, and
    /// finally at full size
    private func estimateShift(_ ps: Small, _ cs: Small, _ pp: Planes, _ cp: Planes, _ rep: inout Report) {
        let w4 = cs.w, h4 = cs.h
        let r8 = max(1, options.transRange / 8)
        // Edge margin (quarter size): no point leaves the picture within the search range, so the inner loops need no
        // bounds checks
        let m4 = r8 * 2 + 4
        guard ps.w == w4, ps.h == h4, w4 > 2 * m4 + 32, h4 > 2 * m4 + 32 else { return }
        var pts: [Int32] = []  // quarter-size positions (y * w4 + x)
        pts.reserveCapacity(16384)
        ps.v.withUnsafeBufferPointer { pv in
            cs.v.withUnsafeBufferPointer { cv in
                for y in m4..<(h4 - m4) {
                    for x in m4..<(w4 - m4) {
                        let i = y * w4 + x
                        let c = Int(cv[i])
                        guard abs(c - Int(pv[i])) > 6 else { continue }
                        let g = abs(Int(cv[i + 1]) - Int(cv[i - 1])) + abs(Int(cv[i + w4]) - Int(cv[i - w4]))
                        if g > 16 { pts.append(Int32(i)) }
                    }
                }
            }
        }
        guard pts.count >= options.transMinPoints else { return }
        if pts.count > options.transPoints {
            let step = Double(pts.count) / Double(options.transPoints)
            pts = (0..<options.transPoints).map { pts[Int(Double($0) * step)] }
        }
        let n = pts.count
        rep.tpoints = n
        // The C values at the points and the P positions (for no shift) are taken once; each shift reads P moved by off
        func cost(_ pv: UnsafePointer<UInt8>, _ cvals: [UInt8], _ idx: [Int32], _ off: Int) -> Int {
            var sum = 0
            cvals.withUnsafeBufferPointer { cvp in
                idx.withUnsafeBufferPointer { ip in
                    for k in 0..<cvp.count {
                        let d = Int(cvp[k]) - Int(pv[Int(ip[k]) - off])
                        sum += d < 0 ? -d : d
                    }
                }
            }
            return sum
        }
        func hits(_ pv: UnsafePointer<UInt8>, _ cvals: [UInt8], _ idx: [Int32], _ off: Int, _ t: Int) -> Int {
            var h = 0
            for k in 0..<cvals.count where abs(Int(cvals[k]) - Int(pv[Int(idx[k]) - off])) <= t { h += 1 }
            return h
        }
        func search(_ pv: UnsafePointer<UInt8>, _ cvals: [UInt8], _ idx: [Int32], _ ww: Int, _ cx: Int, _ cy: Int, _ r: Int) -> (Int, Int) {
            var best = Int.max, bx = cx, by = cy
            for sy in (cy - r)...(cy + r) {
                for sx in (cx - r)...(cx + r) {
                    let e = cost(pv, cvals, idx, sy * ww + sx)
                    if e < best { best = e; bx = sx; by = sy }
                }
            }
            return (bx, by)
        }
        // Wide at 1/8 size (up to 600 points), then ±2 at 1/4 size
        let w8 = w4 / 2, h8 = h4 / 2
        var p8 = [UInt8](repeating: 0, count: w8 * h8), c8 = p8
        ps.v.withUnsafeBufferPointer { pv in
            cs.v.withUnsafeBufferPointer { cv in
                for y in 0..<h8 {
                    for x in 0..<w8 {
                        let i = (y * 2) * w4 + x * 2
                        p8[y * w8 + x] = UInt8((Int(pv[i]) + Int(pv[i + 1]) + Int(pv[i + w4]) + Int(pv[i + w4 + 1]) + 2) >> 2)
                        c8[y * w8 + x] = UInt8((Int(cv[i]) + Int(cv[i + 1]) + Int(cv[i + w4]) + Int(cv[i + w4 + 1]) + 2) >> 2)
                    }
                }
            }
        }
        let st8 = max(1, n / 600)
        var idx8: [Int32] = [], cv8: [UInt8] = []
        for k in stride(from: 0, to: n, by: st8) {
            let i = Int(pts[k]), x = i % w4, y = i / w4
            let j = (y / 2) * w8 + x / 2
            idx8.append(Int32(j))
            cv8.append(c8[j])
        }
        let b8 = p8.withUnsafeBufferPointer { search($0.baseAddress!, cv8, idx8, w8, 0, 0, r8) }
        let cv4 = pts.map { cs.v[Int($0)] }
        let (b4, h4n) = ps.v.withUnsafeBufferPointer { pv -> ((Int, Int), Int) in
            let b = search(pv.baseAddress!, cv4, pts, w4, b8.0 * 2, b8.1 * 2, 2)
            return (b, hits(pv.baseAddress!, cv4, pts, b.1 * w4 + b.0, options.transMatch))
        }
        rep.tacc4 = Double(h4n) / Double(n)
        rep.tdx = b4.0 * 4
        rep.tdy = b4.1 * 4
        // If it already matches poorly at 1/4 size (3D scene: the picture does not move as one piece), skip the full-size
        // refinement
        guard rep.tacc4 >= options.transEarly, max(abs(b4.0), abs(b4.1)) * 4 + 2 >= options.transMinShift else { return }
        // Full size (the point is (1,1) in each 4x4 cell). Reads the luma plane directly (RGhA through the luma helper)
        let rF = 2
        let cF = pts.map { cp.luma(Int($0) % w4 * 4 + 1, Int($0) / w4 * 4 + 1) }
        // On the P side, the values around each point for all shift candidates (5x5) are read once
        let side = 2 * rF + 1
        var pF = [UInt8](repeating: 0, count: n * side * side)
        let c0 = (b4.0 * 4, b4.1 * 4)
        for k in 0..<n {
            let x = Int(pts[k]) % w4 * 4 + 1, y = Int(pts[k]) / w4 * 4 + 1
            for j in 0..<side {
                for i in 0..<side {
                    pF[(k * side + j) * side + i] = pp.luma(x - c0.0 - (i - rF), y - c0.1 - (j - rF))
                }
            }
        }
        var best = Int.max, bi = rF, bj = rF
        pF.withUnsafeBufferPointer { pf in
            cF.withUnsafeBufferPointer { cf in
                for j in 0..<side {
                    for i in 0..<side {
                        var sum = 0
                        var o = j * side + i
                        for k in 0..<n {
                            let d = Int(cf[k]) - Int(pf[o])
                            sum += d < 0 ? -d : d
                            o += side * side
                        }
                        if sum < best { best = sum; bi = i; bj = j }
                    }
                }
            }
        }
        rep.tdx = c0.0 + (bi - rF)
        rep.tdy = c0.1 + (bj - rF)
        var hit = 0
        // The matching share is also counted per region of a 3x3 split. A full-screen map matches the same shift in every
        // region, but in a 3D scene (camera circling a person or moving at an angle) the regions with people and objects
        // in front move differently and only they are low. With the overall share alone, a scene with a face in front of
        // a barred window scored 0.70 to 0.97 like a map, and the hair edges were torn
        var rn = [Int](repeating: 0, count: 9), rh = [Int](repeating: 0, count: 9)
        for k in 0..<n {
            let i = Int(pts[k]), rx = min(2, (i % w4) * 3 / w4), ry = min(2, (i / w4) * 3 / h4)
            let ri = ry * 3 + rx
            rn[ri] += 1
            if abs(Int(cF[k]) - Int(pF[(k * side + bj) * side + bi])) <= options.transMatch { hit += 1; rh[ri] += 1 }
        }
        rep.tacc = Double(hit) / Double(n)
        let rMin = max(options.transRegionPoints, n / 30)
        var fr: [Double] = []
        for ri in 0..<9 where rn[ri] >= rMin { fr.append(Double(rh[ri]) / Double(rn[ri])) }
        fr.sort()
        // The lowest region is forgiven: on a map screen, points next to static UI (an icon column, a legend) land on the
        // UI when read shifted, so that one region is low
        rep.tregion = fr.count >= 2 ? fr[1] : (fr.first ?? 1.0)
        rep.tregion1 = fr.first ?? 1.0
        rep.translated = options.translation && max(abs(rep.tdx), abs(rep.tdy)) >= options.transMinShift && rep.tacc >= options.transAccept
            && rep.tregion >= options.transRegionMin
    }

    // MARK: - Subtitle change

    /// Where did the letter-shaped pattern of tile (rx, ry) of the band (full size 16x16) in frame a move to in frame b
    /// (for the subtitle-change decision)?
    /// Only the tile's letter pixels (bright strokes, TextMap.core) and swRing pixels right around them (any luma; the
    /// subtitle's own outline) are compared, not the background: a subtitle that stays while only the background behind
    /// it changes (and so is a text tile in one frame only) then matches in place, and a subtitle newly appearing on a
    /// bright background has to match with its outline as well as its white strokes, so it does not match by chance.
    /// Widening the ring to 2 pixels to gather dark pixels mixed in the background (a dark shirt) and a subtitle that
    /// stayed no longer matched (30 to 55); with letter pixels only, a new subtitle on a white background matched by chance
    /// (median 14.6) and its appearance was missed.
    /// Candidate shifts (in place, the picture shift, shifts that neighbouring tiles found in this frame) are tried
    /// with ±2 first; if none matches, the whole tile is searched widely at quarter size over ±swMoveRange pixels and the
    /// best three are refined at full size ±3. Returns the shift with the smallest mean luma difference and that value
    private func tileMotion(_ a: Planes, _ b: Planes, _ sa: Small?, _ sb: Small?, _ tm: TextMap, _ rx: Int, _ ry: Int,
                            _ cands: [(Int, Int)]) -> (sad: Double, dx: Int, dy: Int) {
        let W = b.w, H = b.h
        let x0 = tm.x0 + rx * 16, y0 = tm.y0 + ry * 16
        let bw = tm.width, bh = tm.height
        // Letter-shaped points: letter pixels in the tile plus points within swRing pixels of them
        var pts: [(Int, Int, Int)] = []  // (x and y in the tile, luma in a)
        for yy in 0..<16 {
            for xx in 0..<16 {
                let bx = rx * 16 + xx, by = ry * 16 + yy
                let i = by * bw + bx
                var take = tm.core[i] != 0
                if !take {
                    let rr = options.swRing
                    outer: for ey in -rr...rr {
                        for ex in -rr...rr {
                            let qx = bx + ex, qy = by + ey
                            if qx >= 0, qy >= 0, qx < bw, qy < bh, tm.core[qy * bw + qx] != 0 { take = true; break outer }
                        }
                    }
                }
                if take { pts.append((xx, yy, Int(tm.luma[i]))) }
            }
        }
        if pts.count > 128 {
            let step = Double(pts.count) / 128
            pts = (0..<128).map { pts[Int(Double($0) * step)] }
        }
        guard pts.count >= 8 else { return (0, 0, 0) }
        func sad(_ dx: Int, _ dy: Int) -> Double {
            var s = 0
            for p in pts {
                let xx = min(W - 1, max(0, x0 + p.0 + dx)), yy = min(H - 1, max(0, y0 + p.1 + dy))
                let d = p.2 - Int(b.luma(xx, yy))
                s += d < 0 ? -d : d
            }
            return Double(s) / Double(pts.count)
        }
        var best = (sad: Double.infinity, dx: 0, dy: 0)
        var seen = Set<Int>()
        func refine(_ cx: Int, _ cy: Int, _ r: Int) {
            for dy in (cy - r)...(cy + r) {
                for dx in (cx - r)...(cx + r) {
                    guard seen.insert((dx + 1024) * 2048 + (dy + 1024)).inserted else { continue }
                    let v = sad(dx, dy)
                    if v < best.sad { best = (v, dx, dy) }
                }
            }
        }
        for c in cands {
            refine(c.0, c.1, 2)
            if best.sad <= options.swMoveSAD { return best }
        }
        // Wide: quarter-size 4x4 cells over ±R/4
        guard let sa, let sb, a.w == sa.w * 4 || a.w / 4 == sa.w else { return best }
        let R = max(1, options.swMoveRange / 4)
        let qx = x0 / 4, qy = y0 / 4
        guard qx + 4 <= sa.w, qy + 4 <= sa.h else { return best }
        var top: [(Int, Int, Int)] = []  // (value, dx, dy) at quarter size
        for dy in -R...R {
            for dx in -R...R {
                var s = 0
                for j in 0..<4 {
                    let yb = min(sb.h - 1, max(0, qy + j + dy))
                    for i in 0..<4 {
                        let xb = min(sb.w - 1, max(0, qx + i + dx))
                        let d = Int(sa.v[(qy + j) * sa.w + qx + i]) - Int(sb.v[yb * sb.w + xb])
                        s += d < 0 ? -d : d
                    }
                }
                top.append((s, dx, dy))
            }
        }
        top.sort { $0.0 < $1.0 }
        for t in top.prefix(3) { refine(t.1 * 4, t.2 * 4, 3) }
        return best
    }

    /// Subtitle change (at least changedTiles text tiles in the band exist in only one real frame): decides the box the
    /// GPU replaces and which real frame it uses. P when the subtitle disappeared or changed, C when it only appeared
    /// (so the previous frame's background is not stamped in the shape of the letters)
    private func switchBox(_ pt: TextMap, _ ct: TextMap, _ prm: inout StaticFixGPU.Params, _ rep: inout Report,
                           skip texts: [StaticFixGPU.Marker] = [], planes: (p: Planes, c: Planes)? = nil,
                           smalls: (p: Small, c: Small)? = nil) {
        let tw = pt.tw, th = pt.th
        var tp = textTiles(pt), tc = textTiles(ct)
        // Tiles under moving text rows (at the previous and next frame positions) do not count as a subtitle change.
        // When a prompt moved inside the subtitle band, the tiles at its leading and trailing edges existed in one frame
        // only and were taken as a changed subtitle; the letter pixels in the box were replaced with the previous frame
        // and the prompt in the in-between frame stayed at its previous position
        if !texts.isEmpty {
            for t in texts {
                for (ox, oy) in [(Int32(0), Int32(0)), (t.dx, t.dy)] {
                    let tx0 = max(0, (Int(t.x0 + ox) - pt.x0) / 16), tx1 = min(tw - 1, (Int(t.x1 + ox) - 1 - pt.x0) / 16)
                    let ty0 = max(0, (Int(t.y0 + oy) - pt.y0) / 16), ty1 = min(th - 1, (Int(t.y1 + oy) - 1 - pt.y0) / 16)
                    guard tx1 >= tx0, ty1 >= ty0, Int(t.x1 + ox) > pt.x0, Int(t.y1 + oy) > pt.y0 else { continue }
                    for ry in ty0...ty1 {
                        for rx in tx0...tx1 { tp[ry * tw + rx] = false; tc[ry * tw + rx] = false }
                    }
                }
            }
        }
        let low = Int32(max(1, options.tileMin / 3))
        var changed = 0, pOnly = 0, cOnly = 0, nText = 0, nMoved = 0
        var rows = [Bool](repeating: false, count: th)
        // Scene patterns that moved: even if a text tile exists in only one frame, when the luma pattern of that 16x16
        // tile is found shifted in the other frame, the scene moved rather than the subtitle changing. In a cutscene with
        // a 3D camera moving 15 to 25 pixels per frame (0.55 to 0.63 matching, so not a pan), white patterns in the band
        // (a dashboard, railings, posts, flowers) were taken as tiles found in one frame only; about a quarter of the
        // in-between frames became subtitle changes, and the letter-shaped pixels in the box were replaced with
        // previous-frame values, so the bottom of those frames broke into doubles and fragments.
        // A subtitle that appears or disappears has white strokes and a black outline found nowhere in the other frame,
        // so it still counts (on flowers as well as on a dark background). Filtering by text row blobs instead missed both
        var moveLog: [String] = []
        var found: [(Int, Int)] = []
        var unexplained = 0
        // Tiles the motion does not explain (1 = previous frame only, 2 = next frame only), and whether two such tiles on
        // the same side touch horizontally (a subtitle is a horizontal row)
        var unexp = [UInt8](repeating: 0, count: tw * th)
        var linePair = false
        let checkMotion = options.swMotion && planes != nil
        for ry in 0..<th {
            for rx in 0..<tw {
                let i = ry * tw + rx
                if tp[i] || tc[i] { nText += 1 }
                let po = tp[i] && ct.tile[i] <= low, co = tc[i] && pt.tile[i] <= low
                guard po || co else { continue }
                // The motion check only decides whether this is a subtitle change: the number of changed tiles, the rows,
                // which frame to use and the box still come from all one-frame tiles
                rows[ry] = true
                if po { changed += 1; pOnly += 1 }
                if co { changed += 1; cOnly += 1 }
                // Whether the pattern moved is checked only until the subtitle change is settled (all tiles when logging)
                guard checkMotion, let pl = planes, !linePair || Self.textLog else { continue }
                let x0 = pt.x0 + rx * 16, y0 = pt.y0 + ry * 16
                // A tile only in the previous frame is searched in the next frame (shift +), a tile only in the next frame
                // in the previous frame (shift −)
                let sgn = po ? 1 : -1
                var cands = [(0, 0), (sgn * rep.tdx, sgn * rep.tdy)]
                for f in found.suffix(6) { cands.append((sgn * f.0, sgn * f.1)) }
                let m = po ? tileMotion(pl.p, pl.c, smalls?.p, smalls?.c, pt, rx, ry, cands)
                           : tileMotion(pl.c, pl.p, smalls?.c, smalls?.p, ct, rx, ry, cands)
                if Self.textLog { moveLog.append(String(format: "(%d,%d %@ %.1f d=%d,%d)", x0, y0, po ? "P" : "C", m.sad, m.dx, m.dy)) }
                // Tiles that moved only up or down (at most swScrollDX horizontally, at least swScrollDY vertically) are a
                // subtitle scrolling up one line and do not count as explained (the same rule as for moving text rows).
                // When one line moved up 42 pixels and a new line appeared, every tile of the old line was explained as
                // moved, the new line overlapped the old line's position and was not a one-frame tile, and the change
                // was missed
                let scroll = abs(m.dx) <= options.swScrollDX && abs(m.dy) >= options.swScrollDY
                if m.sad <= options.swMoveSAD, !scroll {
                    nMoved += 1
                    found.append((sgn * m.dx, sgn * m.dy))
                } else {
                    unexplained += 1
                    let side: UInt8 = po ? 1 : 2
                    unexp[i] |= side
                    if rx > 0, unexp[i - 1] & side != 0 { linePair = true }
                    if rx + 1 < tw, unexp[i + 1] & side != 0 { linePair = true }
                }
            }
        }
        rep.textTiles = nText
        rep.changed = changed
        rep.swMoved = nMoved
        if Self.textLog, changed > 0 {
            let bx = texts.map { "(\($0.x0),\($0.y0),\($0.x1),\($0.y1) d=\($0.dx),\($0.dy))" }.joined(separator: " ")
            FileHandle.standardError.write("tx sw changed \(changed) moved \(nMoved) unexplained \(unexplained) pair \(linePair ? 1 : 0) shift \(rep.tdx),\(rep.tdy): \(moveLog.joined(separator: " ")) | texts \(bx)\n".data(using: .utf8)!)
        }
        // A subtitle change needs at least changedTiles one-frame text tiles that scene motion does not explain, two of
        // them touching horizontally on the same side (previous only or next only). A subtitle is a horizontal row, so
        // when it appears or disappears neighbouring tiles change together (every real change checked by reading the
        // text in the test recordings did). Flowers, swaying leaves and subtitles whose background alone changed left
        // 2 to 4 unexplained tiles scattered (diagonally or vertically)
        if checkMotion, unexplained < options.changedTiles || !linePair { return }
        guard changed >= options.changedTiles else { return }
        // A box around all text tiles of the rows with changed tiles (and one row around), plus one tile
        var x0 = tw, x1 = -1, y0 = th, y1 = -1
        for ry in 0..<th where rows[max(0, ry - 1)] || rows[ry] || rows[min(th - 1, ry + 1)] {
            for rx in 0..<tw where tp[ry * tw + rx] || tc[ry * tw + rx] {
                x0 = min(x0, rx); x1 = max(x1, rx); y0 = min(y0, ry); y1 = max(y1, ry)
            }
        }
        guard x1 >= x0, y1 >= y0 else { return }
        rep.switched = true
        prm.useSw = 1
        prm.swSrc = pOnly > 0 ? 0 : 1
        prm.swMaskP = pOnly > 0 ? 1 : 0
        prm.swMaskC = 1
        // On the left, widen to the speaker's name (green, blue, yellow or other colored letters). Names are not found as
        // neutral text tiles; widening by 1 tile cut off the first letter, and a fixed 6 tiles (96 pixels) still cut off
        // longer names. From the first text tile, tiles with colored letter-shaped pixels are joined to the left, skipping
        // up to nameGapTiles empty tiles. Inside the box only letter-shaped pixels are replaced, so widening it barely
        // touches the background
        var left = x0, gap = 0, k = x0 - 1
        let nameMin = Int32(max(1, options.nameTileMin))
        while k >= 0 && x0 - k <= options.nameMaxTiles {
            var hit = false
            for ry in y0...y1 where pt.nameTile[ry * tw + k] >= nameMin || ct.nameTile[ry * tw + k] >= nameMin {
                hit = true
                break
            }
            if hit {
                left = k
                gap = 0
            } else {
                gap += 1
                if gap > options.nameGapTiles { break }
            }
            k -= 1
        }
        // If the name reaches the left end of the band, nothing beyond the band can be seen, so namePadTiles more. Even
        // without a name the box is never narrower than the earlier default (6 tiles)
        var bxTile = min(x0 - 6, left - 1)
        if left == 0 { bxTile = min(bxTile, -options.namePadTiles) }
        rep.nameTiles = x0 - left
        prm.bx0 = Int32(max(0, pt.x0 + bxTile * 16))
        prm.bx1 = Int32(min(pt.x0 + tw * 16 + 96, pt.x0 + (x1 + 7) * 16))
        prm.by0 = Int32(pt.y0 + max(0, y0 - 1) * 16)
        prm.by1 = Int32(pt.y0 + min(th, y1 + 2) * 16)
    }

    // MARK: - Buffer access

    private struct Planes {
        enum Kind { case yuv420, rgbaHalf }
        let kind: Kind
        let w: Int, h: Int
        /// yuv420: luma plane; rgbaHalf: pixels (Float16 per channel, R G B A)
        let y: UnsafeMutablePointer<UInt8>
        let yBPR: Int
        /// yuv420: Cb/Cr plane (unused for rgbaHalf)
        let c: UnsafeMutablePointer<UInt8>
        let cBPR: Int

        /// Luma (0 to 255, video range 16 to 235)
        @inline(__always) func luma(_ x: Int, _ yy: Int) -> UInt8 {
            switch kind {
            case .yuv420:
                return y[yy * yBPR + x]
            case .rgbaHalf:
                let px = UnsafeRawPointer(y + yy * yBPR + x * 8).assumingMemoryBound(to: Float16.self)
                let v = 16 + 219 * (0.2126 * Float(px[0]) + 0.7152 * Float(px[1]) + 0.0722 * Float(px[2]))
                return v.isFinite ? UInt8(min(255, max(0, v + 0.5))) : 0
            }
        }

        /// Almost colorless: yuv420 |Cb-128| and |Cr-128| ≤ t; rgbaHalf (largest channel - smallest channel) ≤ t/128
        @inline(__always) func neutral(_ x: Int, _ yy: Int, _ t: Int) -> Bool {
            switch kind {
            case .yuv420:
                let row = c + (yy >> 1) * cBPR + (x >> 1) * 2
                return abs(Int(row[0]) - 128) <= t && abs(Int(row[1]) - 128) <= t
            case .rgbaHalf:
                let px = UnsafeRawPointer(y + yy * yBPR + x * 8).assumingMemoryBound(to: Float16.self)
                let r = Float(px[0]), g = Float(px[1]), b = Float(px[2])
                return max(r, max(g, b)) - min(r, min(g, b)) <= Float(t) / 128
            }
        }
    }

    private static func withPlanes<R>(_ pb: CVPixelBuffer, write: Bool, _ body: (Planes) -> R) -> R? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let kind: Planes.Kind
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard CVPixelBufferGetPlaneCount(pb) == 2 else { return nil }
            kind = .yuv420
        case kCVPixelFormatType_64RGBAHalf:
            kind = .rgbaHalf
        default:
            return nil
        }
        let flags: CVPixelBufferLockFlags = write ? [] : .readOnly
        guard CVPixelBufferLockBaseAddress(pb, flags) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, flags) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        switch kind {
        case .yuv420:
            guard let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return nil }
            return body(Planes(kind: kind, w: w, h: h,
                               y: y.assumingMemoryBound(to: UInt8.self), yBPR: CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                               c: c.assumingMemoryBound(to: UInt8.self), cBPR: CVPixelBufferGetBytesPerRowOfPlane(pb, 1)))
        case .rgbaHalf:
            guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
            let p = base.assumingMemoryBound(to: UInt8.self)
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            return body(Planes(kind: kind, w: w, h: h, y: p, yBPR: bpr, c: p, cBPR: bpr))
        }
    }
}
