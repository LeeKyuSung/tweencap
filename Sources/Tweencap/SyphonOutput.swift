import AppKit
import Foundation
import Metal
import QuartzCore
import Syphon

/// Renders every frame at a fixed size (1920x1080 by default), independent of the window, and publishes it via Syphon.
/// OBS receives it with a "Syphon Client" source. The picture stays the same when the window is small, covered or
/// minimized.
///
/// The window draws on display refresh (CADisplayLink), but the system throttles refresh for covered windows and the
/// drawable follows the window size. So the output runs on its own thread: it wakes at the next frame's display time
/// and publishes each frame once.
final class SyphonOutput: @unchecked Sendable {
    struct Snapshot {
        var published = 0
        var hasClients = false
    }

    let width: Int
    let height: Int
    private let pipeline: Pipeline
    private let renderer: Renderer
    private let server: SyphonMetalServer
    private let target: MTLTexture
    private let lock = NSLock()
    private var running = true
    private var stopped = false
    private var detail = true
    private var published = 0
    private let finished = DispatchSemaphore(value: 0)

    init?(pipeline: Pipeline, name: String = "Tweencap", width: Int = 1920, height: Int = 1080) {
        // A separate renderer, so the window and the output do not share a command queue or texture cache
        guard let renderer = Renderer() else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                            mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        let made: SyphonMetalServer? = SyphonMetalServer(name: name, device: renderer.device, options: nil)
        guard let target = renderer.device.makeTexture(descriptor: desc), let server = made else { return nil }
        self.pipeline = pipeline
        self.renderer = renderer
        self.server = server
        self.target = target
        self.width = width
        self.height = height
        let t = Thread { [self] in loop() }
        t.name = "tweencap.syphon"
        t.qualityOfService = .userInteractive
        t.start()
    }

    var detailEnabled: Bool {
        get { lock.withLock { detail } }
        set { lock.withLock { detail = newValue } }
    }

    /// Frames published since the last call, and whether a client such as OBS is connected
    func snapshot() -> Snapshot {
        let clients = server.hasClients
        return lock.withLock {
            defer { published = 0 }
            return Snapshot(published: published, hasClients: clients)
        }
    }

    /// Stops publishing and takes the Syphon server down (it disappears from OBS's list). Waits briefly for the thread.
    func stop() {
        let first = lock.withLock { () -> Bool in
            defer { running = false; stopped = true }
            return !stopped
        }
        if first { _ = finished.wait(timeout: .now() + 0.2) }
    }

    private var isRunning: Bool { lock.withLock { running } }

    private func loop() {
        var lastID = -1
        var lastTime = -Double.infinity
        while isRunning {
            let now = CACurrentMediaTime()
            // Publish frames in order without skipping (taking only the newest skipped bunched-up frames and OBS briefly
            // showed 30 fps)
            if let f = pipeline.nextFrame(afterTime: lastTime, at: now), f.id != lastID {
                lastID = f.id
                lastTime = f.displayTime
                publish(f)
            }
            // Wake at the next frame's display time, and at least every 4 ms in case a new frame was queued meanwhile
            let next = pipeline.nextDisplayTime(after: lastTime) ?? .infinity
            Self.sleep(until: min(max(next, now + 0.001), now + 0.004))
        }
        server.stop()
        finished.signal()
    }

    private func publish(_ f: OutFrame) {
        // Do not render without a client (publishing starts with the next frame once OBS connects)
        guard server.hasClients else { return }
        let region = NSRect(x: 0, y: 0, width: width, height: height)
        // OBS's Syphon source reads the image in OpenGL orientation (bottom row first). Published as is, a Metal texture
        // shows upside down, so it is rendered flipped and then copied as is (flipped: false allows the fast copy).
        let ok = renderer.render(f, into: target, detail: detailEnabled, flipY: true) { [server, target] cb in
            server.publishFrameTexture(target, on: cb, imageRegion: region, flipped: false)
        }
        if ok { lock.withLock { published += 1 } }
    }

    private static let ticksPerSecond: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return 1e9 * Double(tb.denom) / Double(tb.numer)
    }()

    /// Sleeps until the given CACurrentMediaTime() time (seconds).
    private static func sleep(until seconds: Double) {
        mach_wait_until(UInt64(seconds * ticksPerSecond))
    }
}
