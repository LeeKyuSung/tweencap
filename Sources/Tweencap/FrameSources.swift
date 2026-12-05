import AVFoundation
import CoreVideo
import FGCore
import Foundation
import QuartzCore

/// A frame source. Calls `onFrame(pixel buffer, host time in seconds)` for every frame it receives.
/// Host time uses the same clock as CACurrentMediaTime().
protocol FrameSource: AnyObject {
    var name: String { get }
    func stop()
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Plays a video file at real-time speed (a stand-in for a capture card when testing). Loops at the end.
final class FileSource: FrameSource {
    let name: String
    private let url: URL
    private let start: Double
    private let length: Double?
    private let onFrame: (CVPixelBuffer, Double) -> Void
    private let onError: (String) -> Void
    private let stopped = Box(false)
    private let lock = NSLock()

    init(url: URL, start: Double, length: Double?,
         onFrame: @escaping (CVPixelBuffer, Double) -> Void, onError: @escaping (String) -> Void) {
        self.url = url
        self.start = start
        self.length = length
        self.onFrame = onFrame
        self.onError = onError
        name = url.lastPathComponent
    }

    func begin() {
        let t = Thread { [self] in loop() }
        t.qualityOfService = .userInteractive
        t.name = "tweencap.file"
        t.start()
    }

    private var isStopped: Bool { lock.withLock { stopped.value } }

    func stop() { lock.withLock { stopped.value = true } }

    private func loop() {
        while !isStopped {
            let sem = DispatchSemaphore(value: 0)
            let result = Box<Result<VideoFileReader, Error>?>(nil)
            let (url, start, length) = (self.url, self.start, self.length)
            Task.detached {
                do { result.value = .success(try await VideoFileReader(url: url, start: start, length: length)) }
                catch { result.value = .failure(error) }
                sem.signal()
            }
            sem.wait()
            guard case .success(let reader) = result.value else {
                if case .failure(let e) = result.value { onError(loc("Could not open the video: \(e)", "영상 열기 실패: \(e)")) }
                return
            }
            var t0: Double?
            var p0 = 0.0
            while !isStopped, let (pb, pts) = reader.next() {
                let ps = pts.seconds
                if t0 == nil {
                    t0 = CACurrentMediaTime()
                    p0 = ps
                }
                let due = t0! + (ps - p0)
                let wait = due - CACurrentMediaTime()
                if wait > 0.001 { Thread.sleep(forTimeInterval: wait - 0.0005) }
                while CACurrentMediaTime() < due {}
                onFrame(pb, due)
            }
            reader.cancel()
        }
    }
}

/// Receives frames from a capture card (macOS treats it as a camera). Audio is played straight to the Mac's output.
final class CaptureSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    let name: String
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "tweencap.capture", qos: .userInteractive)
    private let onFrame: (CVPixelBuffer, Double) -> Void
    private var errorObserver: NSObjectProtocol?

    static func videoDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }

    static func audioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio,
                                         position: .unspecified).devices
    }

    /// The largest format that can run at 60 Hz
    static func bestFormat(_ device: AVCaptureDevice, maxHeight: Int = 2160) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Int(d.height) <= maxHeight && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.9 }
        }
        return candidates.max { a, b in
            let da = CMVideoFormatDescriptionGetDimensions(a.formatDescription)
            let db = CMVideoFormatDescriptionGetDimensions(b.formatDescription)
            return Int(da.width) * Int(da.height) < Int(db.width) * Int(db.height)
        }
    }

    static func describe(_ f: AVCaptureDevice.Format) -> String {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let fps = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
        let sub = fourCC(CMFormatDescriptionGetMediaSubType(f.formatDescription))
        return String(format: "%dx%d %.0fHz %@", d.width, d.height, fps, sub)
    }

    /// `onError` is called on the main thread when the session stops with a runtime error.
    init(device: AVCaptureDevice, format: AVCaptureDevice.Format?, audio: AVCaptureDevice?,
         onFrame: @escaping (CVPixelBuffer, Double) -> Void, onError: @escaping (String) -> Void) throws {
        self.onFrame = onFrame
        name = device.localizedName
        super.init()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else { throw FGError.setup("cannot add capture input") }
        session.addInput(input)
        if let format {
            try device.lockForConfiguration()
            device.activeFormat = format
            if let range = format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate >= 59.9 }) {
                device.activeVideoMinFrameDuration = range.minFrameDuration
                device.activeVideoMaxFrameDuration = range.minFrameDuration
            }
            device.unlockForConfiguration()
        }
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw FGError.setup("cannot add capture output") }
        session.addOutput(output)
        if let audio, let ain = try? AVCaptureDeviceInput(device: audio), session.canAddInput(ain) {
            session.addInput(ain)
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = 1
            if session.canAddOutput(preview) { session.addOutput(preview) }
        }
        session.commitConfiguration()
        errorObserver = NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                                               object: session, queue: .main) { n in
            let error = n.userInfo?[AVCaptureSessionErrorKey] as? Error
            onError(error?.localizedDescription ?? "unknown error")
        }
    }

    func begin() {
        let s = session
        queue.async { s.startRunning() }
    }

    func stop() {
        if let o = errorObserver {
            NotificationCenter.default.removeObserver(o)
            errorObserver = nil
        }
        let s = session
        queue.async { s.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if let clock = session.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        onFrame(pb, CMTimeGetSeconds(pts))
    }
}
