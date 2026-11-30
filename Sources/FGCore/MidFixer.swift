import CoreVideo
import Foundation

/// Repairs in-between frames.
///
/// The interpolation engine (VTFrameProcessor) estimates motion for the whole picture and ruins the in-between frame in
/// two situations. Only then is the frame (or part of it) replaced with the real frame.
/// 1. Scene cut: when the real frames before and after show different scenes, the result is the two scenes melted
///    together → output the previous real frame instead (the old scene lasts 33 ms longer and the cut lands where it
///    would at 30 fps).
/// 2. Subtitle artifacts, inside the subtitle band:
///    (a) static subtitle text gets darker in the in-between frame (background motion drags across the letters and
///        smears them) or shifted letter fragments appear next to the text,
///    (b) a subtitle appears, disappears or changes (the old text stays half visible)
///    → replace the subtitle area (16x16 tiles with text plus one tile around them) with the previous real frame,
///    blending the edges over 16 pixels. Intact subtitles are left alone (the background stays at 60 fps).
///
/// Runs on the CPU. Handles 8-bit 4:2:0 biplanar (420v, 420f — the app's low-latency interpolation) and 16-bit float
/// RGBA (RGhA, used by frame rate conversion). Other formats are passed through unchanged.
public final class MidFixer {
    public struct Options: Sendable {
        public var sceneCut = true
        public var subtitle = true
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
        /// Also measure the blend ratio (recorded only, not used for decisions). Reads the in-between frame once more,
        /// so it is off by default.
        public var measureBlend = false
        public init() {}
    }

    public enum Action: String, Sendable { case none, cut, subtitle = "sub" }

    public struct Report: Sendable {
        public var action: Action = .none
        public var note = ""
        // Scene cut measurements
        public var r0 = 0.0, rg = 0.0, rl = 0.0, hist = 0.0, blend = 0.0
        public var shiftX = 0, shiftY = 0
        // Subtitle measurements (dark and ghost are whole-band ratios, for reference)
        public var staticText = 0, darkFrac = 0.0, ghostFrac = 0.0, changed = 0, textTiles = 0
        public var damagedTiles = 0, ghostTiles = 0, replaced = 0

        public static let header = "action\tr0\trg\trl\thist\tblend\tdx\tdy\tstatic\tdark\tghost\tchanged\ttext_tiles\tdamaged\tghost_tiles\treplaced\tnote"
        public var line: String {
            String(format: "%@\t%.2f\t%.2f\t%.2f\t%.3f\t%.3f\t%d\t%d\t%d\t%.4f\t%.4f\t%d\t%d\t%d\t%d\t%d\t%@",
                   action.rawValue, r0, rg, rl, hist, blend, shiftX, shiftY, staticText, darkFrac, ghostFrac,
                   changed, textTiles, damagedTiles, ghostTiles, replaced, note)
        }
    }

    public var options: Options

    public init(options: Options = Options()) { self.options = options }

    /// Previous frame P, next frame C, interpolated frame M (same size and format). Returns the repaired frame:
    /// P itself at a cut, M repaired in place when subtitles were fixed, otherwise M unchanged.
    public func fix(previous p: CVPixelBuffer, current c: CVPixelBuffer, mid m: CVPixelBuffer) -> (output: CVPixelBuffer, report: Report) {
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
        var width: Int { tw * 16 }
        var height: Int { th * 16 }
    }

    private struct Info {
        let thumb: Thumb
        let text: TextMap?
    }

    private var cached: (key: UnsafeMutableRawPointer, sig: [UInt8], info: Info)?

    private func frameInfo(_ pb: CVPixelBuffer, _ pl: Planes, keepAsCurrent: Bool) -> Info {
        let key = Unmanaged.passUnretained(pb).toOpaque()
        let sig = Self.signature(pl)
        if let c = cached, c.key == key, c.sig == sig {
            return c.info
        }
        let info = Info(thumb: Self.thumbnail(pl), text: options.subtitle ? textMap(pl) : nil)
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
        let ty = UInt8(clamping: options.textY), oy = UInt8(clamping: options.outlineY)
        let chroma = options.textChroma
        let checkOutline = options.outlineY < 255 && r > 0
        lm.withUnsafeBufferPointer { l in
            for yy in 0..<bh {
                let base = (yy + r) * W + r
                for xx in 0..<bw {
                    let v = l[base + xx]
                    luma[yy * bw + xx] = v
                    if v < ty { continue }
                    if checkOutline {
                        // Letter strokes have an outline both horizontally and vertically. Checking one direction only
                        // took the edge between a letterbox bar and a bright picture for text, and most in-between
                        // frames of a cutscene without any subtitle got "repaired".
                        var dh = false, dv = false
                        var k = 1
                        while k <= r && !(dh && dv) {
                            if !dh && (l[base + xx - k] <= oy || l[base + xx + k] <= oy) { dh = true }
                            if !dv && (l[base + xx - k * W] <= oy || l[base + xx + k * W] <= oy) { dv = true }
                            k += 1
                        }
                        if !(dh && dv) { continue }
                    }
                    if !p.neutral(b.x0 + xx, b.y0 + yy, chroma) { continue }
                    core[yy * bw + xx] = 1
                    tile[(yy >> 4) * b.tw + (xx >> 4)] += 1
                }
            }
        }
        return TextMap(x0: b.x0, y0: b.y0, tw: b.tw, th: b.th, luma: luma, core: core, tile: tile)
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
