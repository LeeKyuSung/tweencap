import CoreMedia
import CoreVideo
import FGCore
import Foundation
import QuartzCore

/// One frame to show.
final class OutFrame {
    enum Kind { case real, mid }
    struct Detail {
        let aFull: CVPixelBuffer
        let bFull: CVPixelBuffer
        let aLow: CVPixelBuffer
        let bLow: CVPixelBuffer
    }

    let id: Int
    let kind: Kind
    /// Host time (seconds) at which to show this frame
    let displayTime: Double
    /// Real frames are at source resolution, in-between frames at interpolation resolution
    let buffer: CVPixelBuffer
    /// The real frames before and after, for detail composite when interpolation runs below source resolution
    let detail: Detail?

    init(id: Int, kind: Kind, displayTime: Double, buffer: CVPixelBuffer, detail: Detail?) {
        self.id = id
        self.kind = kind
        self.displayTime = displayTime
        self.buffer = buffer
        self.detail = detail
    }
}

/// Incoming frames → drop repeats → make in-between frames → stamp display times and queue them.
///
/// Display time = capture time + delay. An in-between frame is shown halfway between its two real frames.
/// It can only be made once the next frame has arrived, so the delay has to cover half a frame interval plus the
/// interpolation time plus a margin. It adapts to recent measurements.
final class Pipeline: @unchecked Sendable {
    struct Snapshot {
        var input = 0
        var unique = 0
        var lateMids = 0
        var drops = 0
        var interpP50 = 0.0
        var interpP95 = 0.0
        var delay = 0.0
        var sourceSize = "-"
        var interpSize = "-"
        /// How the interpolation size was chosen (measured times per tried size)
        var sizeChoice = ""
        var status = ""
        /// Interpolation errors and engine exceptions skipped so far (cumulative). The app keeps running and only that
        /// in-between frame is skipped
        var interpErrors = 0
        /// In-between frame repair (MidFixer) since the last call: replaced by the previous real frame at a scene cut,
        /// text repaired per pixel, and among those: whole-picture pans (full-screen map) composited, moving markers
        /// redrawn, moving text rows drawn, subtitle changes
        var fixCuts = 0
        var fixPixels = 0
        var fixTrans = 0
        var fixMarks = 0
        var fixTexts = 0
        var fixSwitch = 0
        /// In-between frames whose top and bottom edge rows were filled since the last call (the interpolation spoils them
        /// at 1080 rows, so this is done whether or not the repair [M] is on)
        var fixEdges = 0
        /// Since the last call: in-between frames that were shown later than their time because they were made late,
        /// and frames skipped while catching up on a backlog
        var lateShown = 0
        var catchUps = 0
    }

    private let lock = NSLock()
    private var queue: [OutFrame] = []
    private var nextID = 0
    private var counters = Snapshot()
    private var interpWindow: [Double] = []
    private var _fgEnabled = true
    private var _maxInterpHeight = 1080
    private var _interpBudget = Pipeline.defaultInterpBudget
    private var generation = 0

    private let continuation: AsyncStream<(CVPixelBuffer, Double, Int)>.Continuation
    private var worker: Task<Void, Never>?

    // Used only inside the worker
    private var interp: Interpolator?
    private var interpFailed = false
    private var fullPool: PixelBufferPool?
    private let transfer: PixelTransfer
    private var dedup = DuplicateDetector()
    private var prev: (full: CVPixelBuffer, low: CVPixelBuffer, time: Double)?
    /// Smoothed capture time of the last frame (for display times) and its raw capture time
    private var smoothT: Double?
    private var lastRawT: Double?
    private var delay = 0.030
    private var required: [Double] = []
    private var warmup = 0
    private var lastDelayUpdate = 0.0
    private var workerGeneration = 0
    /// Consecutive interpolation failures (reset on success)
    private var interpErrorStreak = 0
    /// Times of engine exceptions within the last minute
    private var exceptionTimes: [Double] = []

    /// In-between frame repair (scene cuts and on-screen text, FGCore MidFixer with the per-pixel method). Both when
    /// interpolating at source size; scene cuts only when interpolating smaller (then static areas such as text are
    /// filled at source resolution by the renderer's detail composite).
    private let fixer: MidFixer = {
        var o = MidFixer.Options()
        o.method = .pixel
        return MidFixer(options: o)
    }()
    private let cutFixer: MidFixer = {
        var o = MidFixer.Options()
        o.method = .pixel
        o.subtitle = false
        return MidFixer(options: o)
    }()
    private var _midFix = false  // set by the app from the remembered value; off by default
    var midFixEnabled: Bool {
        get { lock.withLock { _midFix } }
        set { lock.withLock { _midFix = newValue } }
    }

    var fgEnabled: Bool {
        get { lock.withLock { _fgEnabled } }
        set { lock.withLock { _fgEnabled = newValue } }
    }

    /// Upper limit for the interpolation height (lines). Changing it picks the size again from the next frame.
    var maxInterpHeight: Int {
        get { lock.withLock { _maxInterpHeight } }
        set {
            lock.withLock {
                _maxInterpHeight = newValue
                generation += 1
            }
        }
    }

    /// Time budget for one interpolation when choosing the size (seconds). 0 turns the speed check off and takes the
    /// largest size that works. Changing it picks the size again from the next frame.
    var interpBudget: Double {
        get { lock.withLock { _interpBudget } }
        set {
            lock.withLock {
                _interpBudget = newValue
                generation += 1
            }
        }
    }

    init() {
        transfer = try! PixelTransfer()
        // Let up to six frames wait when processing falls behind briefly, instead of dropping new ones
        // (a dropped frame widens the gap to 66 ms and looks like 30 fps)
        let (stream, cont) = AsyncStream<(CVPixelBuffer, Double, Int)>.makeStream(bufferingPolicy: .bufferingNewest(6))
        continuation = cont
        worker = Task.detached(priority: .userInitiated) { [unowned self] in
            for await (pb, t, gen) in stream {
                await self.handle(pb, t, gen)
            }
        }
    }

    /// Called on the source's thread. When processing falls behind, the oldest frames are dropped.
    func submit(_ pb: CVPixelBuffer, time: Double) {
        let gen = lock.withLock { () -> Int in
            counters.input += 1
            return generation
        }
        if case .dropped = continuation.yield((pb, time, gen)) {
            lock.withLock { counters.drops += 1 }
        }
    }

    /// When the source changes: clear the queue and the state.
    func reset() {
        lock.withLock {
            queue.removeAll()
            generation += 1
            counters.status = ""
        }
    }

    /// The most recent frame due by `target`.
    /// The window (every refresh) and the Syphon output (every frame time) both call this, so frames are not removed;
    /// only frames more than 0.1 s old are dropped from the queue.
    func frame(at target: Double) -> OutFrame? {
        lock.lock()
        defer { lock.unlock() }
        var idx = -1
        for i in 0..<queue.count {
            if queue[i].displayTime <= target { idx = i } else { break }
        }
        guard idx >= 0 else { return nil }
        let f = queue[idx]
        var stale = 0
        while stale < idx && queue[stale].displayTime < target - 0.1 { stale += 1 }
        if stale > 0 { queue.removeFirst(stale) }
        return f
    }

    /// The next frame in order: the earliest frame after the last one shown (display time `last`) that is already due.
    /// Taking the most recent one instead skipped a frame whenever capture timing jitter put two frames into one refresh,
    /// which briefly looked like 30 fps. When far behind (more than three frames due), it catches up with the newest.
    func nextFrame(afterTime last: Double, at target: Double) -> OutFrame? {
        lock.lock()
        defer { lock.unlock() }
        var first = -1
        var latest = -1
        var count = 0
        for i in 0..<queue.count {
            let f = queue[i]
            if f.displayTime > target { break }
            if f.displayTime > last {
                if first < 0 { first = i }
                latest = i
                count += 1
            }
        }
        guard first >= 0 else { return nil }
        // When several frames are due at once, skip only one per refresh so the window catches up gradually.
        // Jumping straight to the latest due frame skipped several frames at once and looked like a teleport.
        // Only a large backlog (more than 6 due frames) still jumps to the latest.
        let idx = count > 6 ? latest : (count >= 3 ? first + 1 : first)
        if idx > first { counters.catchUps += idx - first }
        let f = queue[idx]
        var stale = 0
        while stale < idx && queue[stale].displayTime < target - 0.1 { stale += 1 }
        if stale > 0 { queue.removeFirst(stale) }
        return f
    }

    /// Display time of the first frame after `t` (the Syphon output wakes up then)
    func nextDisplayTime(after t: Double) -> Double? {
        lock.withLock { queue.first { $0.displayTime > t }?.displayTime }
    }

    /// Counts since the last call (for per-second rates) and the current state
    func snapshot() -> Snapshot {
        lock.withLock {
            var s = counters
            let sorted = interpWindow.sorted()
            if !sorted.isEmpty {
                s.interpP50 = sorted[sorted.count / 2]
                s.interpP95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
            }
            counters.input = 0
            counters.unique = 0
            counters.lateMids = 0
            counters.drops = 0
            counters.fixCuts = 0
            counters.fixPixels = 0
            counters.fixTrans = 0
            counters.fixMarks = 0
            counters.fixTexts = 0
            counters.fixSwitch = 0
            counters.fixEdges = 0
            counters.lateShown = 0
            counters.catchUps = 0
            return s
        }
    }

    // MARK: - worker

    private func setStatus(_ s: String) { lock.withLock { counters.status = s } }

    private func handle(_ pb: CVPixelBuffer, _ t: Double, _ gen: Int) async {
        if gen != workerGeneration {
            // The source or a setting changed → start over
            workerGeneration = gen
            interp?.end()
            interp = nil
            interpFailed = false
            prev = nil
            smoothT = nil
            lastRawT = nil
            dedup.reset()
            required.removeAll()
        }
        // More than 25 ms after the last kept frame, take the frame as new even if it barely differs.
        // A 30 fps game sends a new frame every 33 ms and its repeat in between (16.7 ms). Judging by difference alone,
        // new frames of nearly still scenes were dropped as repeats and the picture stuttered.
        let sinceLast = prev.map { t - $0.time } ?? .infinity
        let (dup, _) = dedup.check(pb, force: sinceLast >= Self.minUniqueInterval)
        if dup { return }
        lock.withLock { counters.unique += 1 }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        if fullPool == nil || fullPool!.width != w || fullPool!.height != h {
            fullPool = try? PixelBufferPool(width: w, height: h,
                                            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, minimumCount: 12)
            interp?.end()
            interp = nil
            interpFailed = false
            prev = nil
            smoothT = nil
            lastRawT = nil
            lock.withLock { counters.sourceSize = "\(w)x\(h)" }
        }
        // Display times snap capture times to the 60 Hz grid. Capture times jitter by a few ms (USB delivery), and used
        // as is they sometimes put two frames into one refresh or none, which briefly looked like 30 fps.
        // The predicted grid time follows the real time by 10% of the error (tracks clock drift) and resets to the real
        // time when the error exceeds 8 ms.
        let st: Double
        if let s = smoothT, let r = lastRawT {
            let n = max(1, ((t - r) / Self.capturePeriod).rounded())
            let predicted = s + n * Self.capturePeriod
            let err = t - predicted
            st = abs(err) > 0.008 ? t : predicted + 0.1 * err
        } else {
            st = t
        }
        let prevSt = smoothT
        smoothT = st
        lastRawT = t
        // Capture and reader buffers must be returned quickly, so copy into our own pool
        guard let pool = fullPool, let full = try? pool.make(), (try? transfer.copy(pb, to: full)) != nil else { return }

        let fg = fgEnabled
        if fg && interp == nil && !interpFailed {
            await configureInterpolator(width: w, height: h, sample: full)
        }
        var low = full
        if let interp, let l = try? interp.prepareSource(full) { low = l }

        if fg, let interp, let p = prev {
            let gap = t - p.time
            if gap > Self.minInterpolationGap && gap < 0.12 {
                do {
                    let fixr = interp.width == w ? fixer : cutFixer
                    let fixOn = midFixEnabled
                    // The repair's checks that need no in-between frame (scene cut, pan, subtitle change, moving markers
                    // and text) run on the CPU while the interpolation runs
                    var plan: MidFixer.PixelPlan?
                    let r: Interpolator.Result
                    if fixOn && fixr.options.method == .pixel {
                        let cur = low
                        async let ir = interp.interpolate(previous: p.low, previousPTS: Self.cmTime(p.time),
                                                          current: cur, currentPTS: Self.cmTime(t))
                        plan = fixr.planPixel(previous: p.low, current: low)
                        r = try await ir
                    } else {
                        r = try await interp.interpolate(previous: p.low, previousPTS: Self.cmTime(p.time),
                                                         current: low, currentPTS: Self.cmTime(t))
                    }
                    interpErrorStreak = 0
                    var midBuf = r.interpolated
                    var detail = interp.width < w ? OutFrame.Detail(aFull: p.full, bFull: full, aLow: p.low, bLow: low) : nil
                    // Top and bottom edge rows: a defect of the interpolation engine at 1080 rows, so they are filled whether
                    // or not the repair [M] is on. With the per-pixel repair on, applyPixel does it first in the same GPU
                    // command; otherwise it is done here on its own
                    var edgeFilled = false
                    if plan == nil {
                        edgeFilled = fixr.fillEdges(previous: p.low, current: low, mid: r.interpolated).pxEdge > 0
                    }
                    // Repair: at a scene cut show the previous real frame (source resolution); if text broke, repair it
                    if fixOn {
                        let (out, rep) = plan.map { fixr.applyPixel($0, previous: p.low, current: low, mid: r.interpolated) }
                            ?? fixr.fix(previous: p.low, current: low, mid: r.interpolated)
                        if rep.pxEdge > 0 { edgeFilled = true }
                        switch rep.action {
                        case .cut:
                            midBuf = p.full
                            detail = nil
                            lock.withLock { counters.fixCuts += 1 }
                        case .subtitle, .pixel:
                            // If out is the previous real frame at interpolation size (pan fallback), show it at source size
                            if out === p.low && interp.width < w { midBuf = p.full; detail = nil } else { midBuf = out }
                            lock.withLock {
                                counters.fixPixels += 1
                                if rep.translated { counters.fixTrans += 1 }
                                if rep.pxMark >= 30 { counters.fixMarks += 1 }
                                if rep.pxText >= 30 { counters.fixTexts += 1 }
                                if rep.switched { counters.fixSwitch += 1 }
                            }
                        case .none:
                            break
                        }
                    }
                    if edgeFilled { lock.withLock { counters.fixEdges += 1 } }
                    let now = CACurrentMediaTime()  // include the repair time in the delay
                    let midTime = (p.time + t) / 2
                    // Measure the delay only at 30 fps spacing (25 to 42 ms). Following longer gaps when the game hitches
                    // would inflate the delay.
                    updateDelay(required: (gap > 0.025 && gap < 0.042) ? now - midTime : nil,
                                interpSeconds: r.seconds, now: now)
                    enqueue(.mid, displayTime: ((prevSt ?? p.time) + st) / 2 + delay, buffer: midBuf, detail: detail,
                            now: now, showBefore: st + delay)
                } catch FGError.processorException(let reason) {
                    replaceBroken(interp, reason: reason)
                } catch {
                    // A failure the engine reported as an error: skip this in-between frame and carry on. After a full
                    // second of failures (30 in a row), end the engine normally and pick the size again on the next frame
                    interpErrorStreak += 1
                    lock.withLock { counters.interpErrors += 1 }
                    setStatus(loc("Interpolation failed (\(interpErrorStreak) in a row, frame skipped): \(error)",
                                  "보간 실패(\(interpErrorStreak)번 연속, 이 장만 건너뜀): \(error)"))
                    if interpErrorStreak >= 30 {
                        interp.end()
                        self.interp = nil
                        interpErrorStreak = 0
                    }
                }
            }
        }
        enqueue(.real, displayTime: st + (fg ? delay : 0.004), buffer: full, detail: nil, now: CACurrentMediaTime())
        prev = (full, low, t)
    }

    /// `showBefore`: when the in-between frame's paired real frame goes out. An in-between frame that is late but still
    /// earlier than that is shown right away.
    private func enqueue(_ kind: OutFrame.Kind, displayTime: Double, buffer: CVPixelBuffer, detail: OutFrame.Detail?, now: Double,
                         showBefore: Double? = nil) {
        lock.lock()
        defer { lock.unlock() }
        var showAt = displayTime
        if kind == .mid && displayTime < now {
            // Dropping late in-between frames made the picture fall to 30 fps for that moment. If it can still be shown
            // before its paired real frame, show it now, a little late. If the real frame is due already, drop it.
            guard let limit = showBefore, now + 0.002 < limit else {
                counters.lateMids += 1
                return
            }
            counters.lateShown += 1
            showAt = now
        }
        nextID += 1
        let f = OutFrame(id: nextID, kind: kind, displayTime: showAt, buffer: buffer, detail: detail)
        // Keep display order (the delay changes when interpolation is toggled, which can reorder frames)
        var i = queue.count
        while i > 0 && queue[i - 1].displayTime > displayTime { i -= 1 }
        queue.insert(f, at: i)
        // Drop the oldest when too many pile up
        if queue.count > 12 { queue.removeFirst(queue.count - 12) }
    }

    /// Delay = 95th percentile of the recently required delay + 4 ms. Raised immediately, lowered slowly.
    private func updateDelay(required r: Double?, interpSeconds: Double, now: Double) {
        // The first calls after setting up an engine are slow and would inflate the delay → skip the first 10
        if warmup < 10 {
            warmup += 1
            return
        }
        if let r { required.append(r) }
        if required.count > 90 { required.removeFirst(required.count - 90) }
        lock.withLock {
            interpWindow.append(interpSeconds)
            if interpWindow.count > 120 { interpWindow.removeFirst(interpWindow.count - 120) }
        }
        guard !required.isEmpty else { return }
        let sorted = required.sorted()
        let worst = sorted[sorted.count - 1]
        // At least 30 ms, so fewer in-between frames arrive too late.
        // At most 160 ms: the time from the capture card's timestamp until the frame reaches the app (USB) can be long,
        // and the required delay often exceeded 100 ms. Whenever it exceeded the cap, in-between frames were dropped
        // and the output fell to 44 to 52 fps.
        // The target is the slowest of the last 90 frames (about 3 s) plus 6 ms. A 95th percentile target left a few
        // percent of in-between frames late; each late one froze the picture for a frame and pushed the next ones back.
        // The delay goes down by 2 ms every 5 s (every change shifts the display rhythm), or by 5 ms every 2 s when it
        // is more than 15 ms above the target.
        let cap = 0.160
        let target = min(max(worst + 0.006, 0.030), cap)
        if target > delay {
            delay = target
        } else {
            let far = delay - target > 0.015
            if now - lastDelayUpdate > (far ? 2.0 : 5.0) {
                delay = max(target, delay - (far ? 0.005 : 0.002))
                lastDelayUpdate = now
            }
        }
        lock.withLock { counters.delay = delay }
    }

    /// When an Objective-C exception is thrown inside the engine (caught by FGObjC): keep the app running and skip
    /// this in-between frame. The broken engine is abandoned untouched (its internal lock stays held, so calling or
    /// ending it crashes), and a new engine of the same size continues from the next frame. More than three exceptions
    /// in a minute means it keeps breaking, so interpolation stops and only real frames are shown (the app and the
    /// Syphon output keep running at 30 fps).
    private func replaceBroken(_ broken: Interpolator, reason: String) {
        broken.abandon()
        interp = nil
        let now = CACurrentMediaTime()
        exceptionTimes = exceptionTimes.filter { now - $0 < 60 } + [now]
        lock.withLock { counters.interpErrors += 1 }
        if exceptionTimes.count > 3 {
            interpFailed = true
            setStatus(loc("\(exceptionTimes.count) engine exceptions in a minute — interpolation stopped, showing real frames only: \(reason)",
                          "보간 엔진 예외가 1분에 \(exceptionTimes.count)번 — 보간을 멈추고 진짜 프레임만 냄: \(reason)"))
            return
        }
        do {
            let ip = try Interpolator(width: broken.width, height: broken.height, mode: broken.mode)
            ip.api = broken.api
            interp = ip
            setStatus(loc("Engine exception → continuing with a new engine (\(broken.width)x\(broken.height)): \(reason)",
                          "보간 엔진 예외 → 새 엔진으로 이어 감(\(broken.width)x\(broken.height)): \(reason)"))
        } catch {
            setStatus(loc("Could not create a new engine — choosing the size again on the next frame: \(error)",
                          "새 보간 엔진을 못 만듦 — 다음 프레임에 크기를 다시 고름: \(error)"))
        }
    }

    /// Chooses the interpolation size: the largest size that works on this Mac and is fast enough.
    ///
    /// Sizes are tried from the largest down. A size has to work (`verify`: the session starts and the result is not
    /// empty) and, unless the budget is 0, its measured interpolation time has to be within the budget. Some Macs start
    /// a session at a size they can only run far too slowly — an M1 Pro on macOS 27 accepts 1080p but needs about 93 ms
    /// per frame (720p: about 6 ms) — so working alone is not enough. When no size is within the budget, the fastest
    /// working size is used.
    private func configureInterpolator(width: Int, height: Int, sample: CVPixelBuffer) async {
        setStatus(loc("Choosing interpolation size", "보간 크기 고르는 중"))
        let cap = maxInterpHeight
        let budget = interpBudget
        var notes: [String] = []
        var fallback: (ip: Interpolator, w: Int, h: Int, t: Double)?
        func adopt(_ ip: Interpolator, _ cw: Int, _ ch: Int, note: String? = nil) {
            if let note { notes.append(note) }
            interp = ip
            warmup = 0
            required.removeAll()
            let choice = notes.joined(separator: ", ")
            lock.withLock {
                counters.interpSize = "\(cw)x\(ch)"
                counters.sizeChoice = choice
            }
            setStatus(loc("Interpolating at \(cw)x\(ch)", "보간 \(cw)x\(ch)") + (choice.isEmpty ? "" : " (\(choice))"))
            NSLog("Tweencap: interpolation size \(cw)x\(ch) [\(choice)]")
        }
        for (cw, ch) in Self.candidateSizes(width: width, height: height, maxHeight: cap) {
            let ip: Interpolator
            do {
                ip = try Interpolator(width: cw, height: ch, mode: .fi)
                try await ip.verify(sample: sample)  // fails here above the size limit
            } catch {
                notes.append("\(ch)p ✗")
                continue
            }
            if budget <= 0 {
                adopt(ip, cw, ch)
                return
            }
            let t: Double
            do {
                t = try await ip.timeInterpolation(sample: sample, abortAbove: budget * 2)
            } catch FGError.processorException {
                ip.abandon()
                notes.append("\(ch)p exception")
                continue
            } catch {
                ip.end()
                notes.append("\(ch)p error")
                continue
            }
            notes.append(String(format: "%dp %.1fms", ch, t * 1000))
            if t <= budget {
                fallback?.ip.end()
                adopt(ip, cw, ch)
                return
            }
            if let f = fallback, f.t <= t {
                ip.end()
            } else {
                fallback?.ip.end()
                fallback = (ip, cw, ch, t)
            }
        }
        if let f = fallback {
            adopt(f.ip, f.w, f.h, note: loc("none within \(Int(budget * 1000))ms, using the fastest",
                                            "\(Int(budget * 1000))ms 안쪽 없음, 가장 빠른 크기"))
            return
        }
        interpFailed = true
        lock.withLock {
            counters.interpSize = loc("none", "없음")
            counters.sizeChoice = notes.joined(separator: ", ")
        }
        setStatus(loc("This Mac cannot interpolate this source", "이 맥에서는 이 크기로 보간할 수 없습니다"))
    }

    static func candidateSizes(width: Int, height: Int, maxHeight: Int) -> [(Int, Int)] {
        var out: [(Int, Int)] = []
        for th in [1080, 900, 720, 540, 360] where th <= height && th <= maxHeight {
            let tw = Int((Double(width) * Double(th) / Double(height)).rounded())
            out.append((tw & ~1, th & ~1))
        }
        if out.isEmpty { out.append((width & ~1, height & ~1)) }
        return out
    }

    static func cmTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600_000) }

    /// Default time budget for one interpolation when choosing the size.
    /// A new source frame arrives every 33.3 ms (30 fps), and interpolation shares the GPU with drawing the window and
    /// the Syphon output, so it has to finish well inside that interval. Measured medians: M4 iMac (macOS 27.2.1) at
    /// 1080p about 19.5 ms during real use → stays at 1080p; M1 Pro (macOS 27) at 1080p about 93 ms → too slow, at
    /// 720p about 6.1 ms → 720p. 25 ms leaves about a quarter of headroom above the M4's 1080p time and is far below
    /// the M1 Pro's 1080p time. Override with --interp-budget-ms (0 turns the speed check off).
    static let defaultInterpBudget = 0.025

    /// After this interval a frame counts as new even if it barely differs. It sits halfway between a 30 fps game's new
    /// frame (33.3 ms) and its repeat (16.7 ms), so a few ms of capture jitter cannot confuse the two.
    static let minUniqueInterval = 0.025
    /// In-between frames are made only when two real frames are further apart than this. A 60 fps game already sends a
    /// new frame every 16.7 ms; interpolating those made 120 frames per second, twice what the window and OBS show, and
    /// spent GPU time the picture does not need (at 1080p one interpolation takes about 20 ms on an M4, so it could not
    /// keep up). 22 ms sits between 60 fps (16.7 ms) and 45 fps (22.2 ms): 60 fps sources pass through as real frames,
    /// and 30 to 45 fps sources are still interpolated.
    static let minInterpolationGap = 0.022
    /// Capture period (60 Hz). Display times snap to this grid.
    static let capturePeriod = 1.0 / 60.0
}
