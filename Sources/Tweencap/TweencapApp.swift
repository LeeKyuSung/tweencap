import AVFoundation
import AppKit
import FGCore
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Command-line options (for testing and measurements)
//   --file VIDEO --start SEC --length SEC   play a video file at real-time speed instead of a capture card (loops)
//   --fg off                                start with interpolation off
//   --midfix on|off                         start with in-between frame repair on or off (default off; [M] is remembered)
//   --max-height 720                        upper limit for the interpolation height
//   --interp-budget-ms 25                   time budget per interpolation when choosing the size (0 = no speed check)
//   --fullscreen                            start in full screen
//   --syphon off                            start with the Syphon output (OBS) off
//   --window 640x360 · --minimize           set the window size, or minimize the window after start
//   --log FILE.jsonl --autoquit SEC         write measurements every 0.5 s and quit after SEC seconds
//   --snapshot PREFIX --snapshot-at SEC     save the first real and in-between frame after SEC seconds as PNG

@main
struct TweencapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup("Tweencap") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 320, minHeight: 180)
                .onAppear { model.start() }
        }
        .defaultSize(width: 1280, height: 760)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(loc("About Tweencap", "Tweencap 정보")) { About.show() }
            }
            CommandGroup(replacing: .help) {
                Button(loc("Tweencap on GitHub", "GitHub의 Tweencap")) { NSWorkspace.shared.open(About.repository) }
                Button(loc("New Versions", "새 판 받기")) { NSWorkspace.shared.open(About.releases) }
            }
            CommandGroup(replacing: .appSettings) {
                Button(loc("Settings…", "설정…")) { model.showPanel = true }
                    .keyboardShortcut(",")
            }
            CommandGroup(replacing: .newItem) {
                Button(loc("Open Video File…", "영상 파일 열기…")) { model.openFilePanel() }
                    .keyboardShortcut("o")
            }
            // The View menu lists the single-key shortcuts. The keys themselves are handled by AppModel.handleKey
            // (a local key monitor sees them before the menu does), so each key acts once.
            CommandGroup(before: .toolbar) {
                Toggle(loc("Settings Panel", "설정 패널"), isOn: $model.showPanel)
                    .keyboardShortcut("h", modifiers: [])
                Divider()
                Toggle(loc("Interpolation (60 fps)", "보간(60fps)"), isOn: $model.fgEnabled)
                    .keyboardShortcut(.space, modifiers: [])
                Toggle(loc("Detail Composite", "선명 합성"), isOn: $model.detailEnabled)
                    .keyboardShortcut("d", modifiers: [])
                Toggle(loc("Repair In-between Frames", "사이 프레임 고침"), isOn: $model.midFixEnabled)
                    .keyboardShortcut("m", modifiers: [])
                Toggle(loc("Send to OBS", "OBS로 내보내기"), isOn: $model.syphonEnabled)
                    .keyboardShortcut("s", modifiers: [])
                Divider()
                Toggle(loc("Stats", "정보"), isOn: $model.showStats)
                    .keyboardShortcut("i", modifiers: [])
                Toggle(loc("FPS Counter", "fps 표시"), isOn: $model.showFps)
                    .keyboardShortcut("p", modifiers: [])
                Divider()
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // Quitting with SIGTERM (e.g. kill over SSH) goes through normal termination, so the Syphon server is taken
        // down and no stale server is left in OBS's list.
        signal(SIGTERM, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        s.setEventHandler { NSApp.terminate(nil) }
        s.resume()
        termSource = s
        // Start right away even if the window does not come to the front. Starting only from the window's onAppear
        // left capture, Syphon, logging and full screen idle when the app was launched behind other apps.
        MainActor.assumeIsolated { AppModel.shared.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct LaunchOptions {
    var file: URL?
    var start: Double = 0
    var length: Double?
    var fgOff = false
    /// --midfix on|off: start with in-between frame repair on or off. Without it, the remembered value (off at first)
    var midFix: Bool?
    var maxHeight: Int?
    /// --interp-budget-ms: time budget per interpolation when choosing the size (0 = no speed check)
    var interpBudgetMS: Double?
    var fullscreen = false
    var syphonOff = false
    var windowSize: CGSize?
    var minimize = false
    var log: URL?
    var autoquit: Double?
    /// Save the first real and in-between frame after this many seconds as PNG (path prefix)
    var snapshot: String?
    var snapshotAt: Double = 5

    static func parse(_ args: [String]) -> LaunchOptions {
        var o = LaunchOptions()
        var i = 1
        func next() -> String? {
            i += 1
            return i < args.count ? args[i] : nil
        }
        while i < args.count {
            switch args[i] {
            case "--file": if let v = next() { o.file = URL(fileURLWithPath: v) }
            case "--start": o.start = Double(next() ?? "") ?? 0
            case "--length": o.length = Double(next() ?? "")
            case "--fg": o.fgOff = next() == "off"
            case "--midfix": o.midFix = next() == "on"
            case "--max-height": o.maxHeight = Int(next() ?? "")
            case "--interp-budget-ms": o.interpBudgetMS = Double(next() ?? "")
            case "--fullscreen": o.fullscreen = true
            case "--syphon": o.syphonOff = next() == "off"
            case "--window":
                let p = (next() ?? "").split(separator: "x").compactMap { Double($0) }
                if p.count == 2 { o.windowSize = CGSize(width: p[0], height: p[1]) }
            case "--minimize": o.minimize = true
            case "--log": if let v = next() { o.log = URL(fileURLWithPath: v) }
            case "--autoquit": o.autoquit = Double(next() ?? "")
            case "--snapshot": o.snapshot = next()
            case "--snapshot-at": o.snapshotAt = Double(next() ?? "") ?? 5
            default: break  // ignore arguments added by the system
            }
            i += 1
        }
        return o
    }
}

@MainActor
final class AppModel: ObservableObject {
    /// One per app, shared so the app delegate can start it before the window exists.
    static let shared = AppModel()

    /// Stats overlay ([I]). Off by default (it can cover parts of the game picture); the choice is remembered
    @Published var showStats = UserDefaults.standard.object(forKey: "showStats") as? Bool ?? false {
        didSet { UserDefaults.standard.set(showStats, forKey: "showStats") }
    }
    /// Small fps counter at the top right ([P]). On by default; the choice is remembered.
    /// Shows the fps sent to OBS while OBS is receiving (what viewers see), otherwise the fps drawn in the window
    @Published var showFps = UserDefaults.standard.object(forKey: "showFps") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showFps, forKey: "showFps") }
    }
    @Published var fpsText = "--fps"
    /// 0 red (below 45), 1 yellow (below 57.5), 2 green
    @Published var fpsLevel = 2
    @Published var showPanel = false
    @Published var fgEnabled = true { didSet { pipeline.fgEnabled = fgEnabled } }
    @Published var detailEnabled = true {
        didSet {
            view?.detailEnabled = detailEnabled
            syphon?.detailEnabled = detailEnabled
        }
    }
    @Published var syphonEnabled = true { didSet { updateSyphon() } }
    /// In-between frame repair: the previous real frame at scene cuts, and on-screen text repaired per pixel on the GPU
    /// (FGCore MidFixer, StaticFixGPU). [M]. Off by default because it costs CPU, GPU time and some delay: on an M1 Pro
    /// MacBook with a 720p video file, the app's average CPU went from 8% to about 20% and the median delay from 49 ms
    /// to about 56 ms. The choice is remembered.
    @Published var midFixEnabled = UserDefaults.standard.bool(forKey: "midFix") {
        didSet {
            pipeline.midFixEnabled = midFixEnabled
            UserDefaults.standard.set(midFixEnabled, forKey: "midFix")
        }
    }
    @Published var maxInterpHeight = 1080 { didSet { pipeline.maxInterpHeight = maxInterpHeight } }
    @Published var statsText = loc("Starting", "시작 중")
    @Published var videoDevices: [AVCaptureDevice] = []
    @Published var audioDevices: [AVCaptureDevice] = []
    @Published var selectedVideo = ""
    @Published var selectedAudio = ""
    /// A notice or error for the user. Setting one opens the settings panel, where it is shown.
    @Published var message = "" { didSet { if !message.isEmpty { showPanel = true } } }
    /// False until the first frame of the current source is shown (the window stays black meanwhile: the
    /// interpolation size is chosen first, about 3.5 s on an M1 Pro), so a status line is shown instead.
    @Published var hasPicture = false
    @Published var waitingText = loc("Starting", "시작 중")
    @Published var sourceName = loc("none", "없음")

    let pipeline = Pipeline()
    private var renderer: Renderer?
    fileprivate weak var view: MetalLayerView?
    private var source: FrameSource?
    private var syphon: SyphonOutput?
    private var activity: NSObjectProtocol?
    private var timer: Timer?
    private var started = false
    private var presentedReal = 0
    private var presentedMid = 0
    private var lastLinkTicks = 0
    private var lastTick = CACurrentMediaTime()
    /// In full screen the cursor hides after 2 s without mouse movement (moving the mouse shows it again)
    fileprivate var lastMouse = NSPoint(x: -1, y: -1)
    fileprivate var lastMouseMove = CACurrentMediaTime()
    fileprivate var cursorHidden = false
    private var startTime = CACurrentMediaTime()
    private var logHandle: FileHandle?
    private var keyMonitor: Any?
    private var options = LaunchOptions()
    /// The capture device that is running (uniqueID), and the one to start as soon as it is connected (after it was
    /// unplugged, or when the remembered device was not connected at launch)
    private var capturingID: String?
    private var waitingForID: String?
    /// Counts capture start requests; only the newest one goes ahead (the settings pickers and a reconnect can both ask)
    private var captureRequest = 0
    private var deviceObservers: [NSObjectProtocol] = []

    func makeView() -> NSView {
        if renderer == nil { renderer = Renderer() }
        guard let renderer else {
            message = loc("Metal is not available", "Metal을 쓸 수 없습니다")
            return NSView()
        }
        let v = MetalLayerView(renderer: renderer)
        v.pipeline = pipeline
        v.detailEnabled = detailEnabled
        v.onPresent = { [weak self] f in
            MainActor.assumeIsolated {
                if f.kind == .mid { self?.presentedMid += 1 } else { self?.presentedReal += 1 }
                if self?.hasPicture == false { self?.hasPicture = true }
                self?.maybeSnapshot(f)
            }
        }
        v.onWindow = { [weak self] in
            MainActor.assumeIsolated { self?.applyLaunchFullscreen() }
        }
        view = v
        return v
    }

    private var launchFullscreenDone = false

    /// --fullscreen: go full screen once, after the window exists. start() can run before the window does, so this is
    /// called both when the window appears and at the end of start(), and acts once both are ready.
    private func applyLaunchFullscreen() {
        guard options.fullscreen, !launchFullscreenDone, let w = view?.window else { return }
        launchFullscreenDone = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if !w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
        }
    }

    private var snapshotsTaken: Set<String> = []

    private func maybeSnapshot(_ f: OutFrame) {
        guard let prefix = options.snapshot, let renderer,
              CACurrentMediaTime() - startTime >= options.snapshotAt else { return }
        func save(_ image: CGImage?, _ tag: String) {
            guard let image, !snapshotsTaken.contains(tag) else { return }
            snapshotsTaken.insert(tag)
            let url = URL(fileURLWithPath: "\(prefix)_\(tag).png") as CFURL
            guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image, nil)
            CGImageDestinationFinalize(dest)
        }
        if f.kind == .real, !snapshotsTaken.contains("real") {
            save(renderer.snapshot(f, detail: false), "real")
        } else if f.kind == .mid, !snapshotsTaken.contains("mid_detail") {
            save(renderer.snapshot(f, detail: true), "mid_detail")
            snapshotsTaken.remove("mid_plain")
            save(renderer.snapshot(f, detail: false), "mid_plain")
        }
    }

    func start() {
        guard !started else { return }
        started = true
        options = LaunchOptions.parse(CommandLine.arguments)
        if options.fgOff { fgEnabled = false }
        if let m = options.midFix { midFixEnabled = m }
        pipeline.midFixEnabled = midFixEnabled  // the remembered value (didSet does not run for the initial value)
        if let h = options.maxHeight { maxInterpHeight = h }
        if let b = options.interpBudgetMS { pipeline.interpBudget = max(0, b) / 1000 }
        if options.syphonOff { syphonEnabled = false } else { updateSyphon() }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            // Take the Syphon server down on quit so OBS does not hold on to a server that is gone
            MainActor.assumeIsolated { self?.syphon?.stop() }
        }
        if let url = options.log {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            logHandle = try? FileHandle(forWritingTo: url)
        }
        refreshDevices()
        observeDevices()
        installKeys()
        startTime = CACurrentMediaTime()
        lastTick = startTime
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        if let file = options.file {
            openFile(url: file, start: options.start, length: options.length)
        } else {
            chooseCaptureAtLaunch()
        }
        applyLaunchFullscreen()  // if there is no window yet, this happens when it appears (onWindow)
        if let size = options.windowSize {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { NSApp.windows.first?.setContentSize(size) }
        }
        if options.minimize {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.windows.first?.miniaturize(nil) }
        }
    }

    /// Turns the Syphon output (to OBS) on and off. While it is on, App Nap and timer coalescing are disabled so frames
    /// go out on time even when the window is covered or minimized.
    private func updateSyphon() {
        if syphonEnabled, syphon == nil {
            guard let out = SyphonOutput(pipeline: pipeline) else {
                message = loc("Could not start the Syphon output", "OBS로 내보내기(Syphon)를 시작하지 못했습니다")
                syphonEnabled = false
                return
            }
            out.detailEnabled = detailEnabled
            syphon = out
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                              reason: "Tweencap Syphon output")
        } else if !syphonEnabled, let out = syphon {
            out.stop()
            syphon = nil
            if let a = activity {
                ProcessInfo.processInfo.endActivity(a)
                activity = nil
            }
        }
    }

    func refreshDevices() {
        videoDevices = CaptureSource.videoDevices()
        audioDevices = CaptureSource.audioDevices()
    }

    /// UserDefaults keys for the capture device last started: video uniqueID and name, audio uniqueID ("" = do not play)
    private enum SavedCapture {
        static let video = "captureVideoID"
        static let videoName = "captureVideoName"
        static let audio = "captureAudioID"
    }

    /// At launch: the remembered capture device. Without one, the only external camera. With two or more, settings
    /// open instead, because the first one can be a USB webcam (its microphone then plays through the speakers and
    /// echoes) rather than the capture card.
    private func chooseCaptureAtLaunch() {
        let saved = UserDefaults.standard
        if let id = saved.string(forKey: SavedCapture.video) {
            if let dev = videoDevices.first(where: { $0.uniqueID == id }) {
                select(dev)
                startCapture()
            } else {
                // Wait for the remembered device rather than starting whatever else is connected
                waitingForID = id
                let name = saved.string(forKey: SavedCapture.videoName) ?? loc("The capture card", "캡처보드")
                message = loc("\(name) is not connected. Capture starts when it is connected, or choose another device here.",
                              "\(name) 장치가 연결돼 있지 않습니다. 연결하면 받기 시작합니다. 다른 장치는 여기서 고를 수 있습니다.")
            }
            return
        }
        let external = videoDevices.filter { $0.deviceType == .external }
        if external.count == 1 {
            select(external[0])
            startCapture()
        } else if external.isEmpty {
            message = loc("No capture card found. Press [O] to open a video file for testing.",
                          "캡처보드가 없습니다. [O]로 영상 파일을 열어 시험할 수 있습니다.")
        } else {
            message = loc("Several capture devices are connected. Choose the capture card here.",
                          "캡처 장치가 여러 개 연결돼 있습니다. 여기서 캡처보드를 고르세요.")
        }
    }

    /// Selects a capture device with the audio remembered for it, or else the audio device of the same name
    private func select(_ dev: AVCaptureDevice) {
        selectedVideo = dev.uniqueID
        let saved = UserDefaults.standard
        if saved.string(forKey: SavedCapture.video) == dev.uniqueID, let audio = saved.string(forKey: SavedCapture.audio),
           audio.isEmpty || audioDevices.contains(where: { $0.uniqueID == audio }) {
            selectedAudio = audio
        } else {
            selectedAudio = matchingAudio(for: dev)?.uniqueID ?? ""
        }
    }

    /// Unplugging the running capture device stops capture with a notice; plugging the same device in again restarts it.
    private func observeDevices() {
        let nc = NotificationCenter.default
        deviceObservers = [
            nc.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { [weak self] n in
                guard let dev = n.object as? AVCaptureDevice else { return }
                let (id, name) = (dev.uniqueID, dev.localizedName)
                MainActor.assumeIsolated { self?.deviceDisconnected(id: id, name: name) }
            },
            nc.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { [weak self] n in
                guard let dev = n.object as? AVCaptureDevice else { return }
                let id = dev.uniqueID
                MainActor.assumeIsolated { self?.deviceConnected(id: id) }
            },
        ]
    }

    private func deviceDisconnected(id: String, name: String) {
        refreshDevices()
        guard id == capturingID else { return }
        stopSource()
        waitingForID = id
        selectedVideo = ""
        message = loc("\(name) was disconnected. Capture starts again when it is connected.",
                      "\(name) 연결이 끊겼습니다. 다시 연결하면 이어서 받습니다.")
    }

    private func deviceConnected(id: String) {
        refreshDevices()
        guard id == waitingForID else { return }
        // A capture card appears as a video device and an audio device, one after the other. Wait a moment so its
        // audio device is in the list before starting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.waitingForID == id else { return }
                self.refreshDevices()
                guard let dev = self.videoDevices.first(where: { $0.uniqueID == id }) else { return }
                self.select(dev)
                self.startCapture()
            }
        }
    }

    private func captureFailed(_ text: String) {
        message = loc("Capture stopped: \(text)", "캡처가 멈췄습니다: \(text)")
    }

    /// The audio device whose name matches the capture card (capture cards usually expose an audio device of the same
    /// name)
    func matchingAudio(for video: AVCaptureDevice) -> AVCaptureDevice? {
        let key = video.localizedName.lowercased()
        return audioDevices.first { a in
            let n = a.localizedName.lowercased()
            return n.contains(key) || key.contains(n)
        }
    }

    func stopSource() {
        source?.stop()
        source = nil
        capturingID = nil
    }

    func openFile(url: URL, start: Double = 0, length: Double? = nil) {
        stopSource()
        waitingForID = nil
        pipeline.reset()
        let p = pipeline
        let fs = FileSource(url: url, start: start, length: length,
                            onFrame: { pb, t in p.submit(pb, time: t) },
                            onError: { [weak self] text in
                                DispatchQueue.main.async { self?.message = text }
                            })
        fs.begin()
        source = fs
        sourceName = url.lastPathComponent
        selectedVideo = ""
        message = ""
        hasPicture = false
    }

    func openFilePanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { openFile(url: url) }
    }

    func startCapture() {
        guard let dev = videoDevices.first(where: { $0.uniqueID == selectedVideo }) else {
            stopSource()
            sourceName = loc("none", "없음")
            return
        }
        let audio = audioDevices.first { $0.uniqueID == selectedAudio }
        let onError: (String) -> Void = { [weak self] text in MainActor.assumeIsolated { self?.captureFailed(text) } }
        captureRequest += 1
        let request = captureRequest
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                message = loc("Camera access is needed (System Settings > Privacy & Security > Camera). macOS treats capture cards as cameras.",
                              "카메라 권한이 필요합니다(시스템 설정 > 개인정보 보호 및 보안 > 카메라). 맥은 캡처보드를 카메라로 봅니다.")
                return
            }
            if audio != nil { _ = await AVCaptureDevice.requestAccess(for: .audio) }
            guard request == captureRequest else { return }  // a newer request replaces this one
            stopSource()
            pipeline.reset()
            do {
                let p = pipeline
                let format = CaptureSource.bestFormat(dev)
                let cs = try CaptureSource(device: dev, format: format, audio: audio,
                                           onFrame: { pb, t in p.submit(pb, time: t) }, onError: onError)
                cs.begin()
                source = cs
                capturingID = dev.uniqueID
                waitingForID = nil
                hasPicture = false
                sourceName = dev.localizedName + (format.map { " (\(CaptureSource.describe($0)))" } ?? "")
                message = ""
                let saved = UserDefaults.standard
                saved.set(dev.uniqueID, forKey: SavedCapture.video)
                saved.set(dev.localizedName, forKey: SavedCapture.videoName)
                saved.set(audio?.uniqueID ?? "", forKey: SavedCapture.audio)
            } catch {
                message = loc("Could not start capture: \(error)", "캡처 시작 실패: \(error)")
            }
        }
    }

    func toggleFullScreen() {
        (NSApp.keyWindow ?? NSApp.windows.first)?.toggleFullScreen(nil)
    }

    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard !event.modifierFlags.contains(.command) else { return event }
            let handled = MainActor.assumeIsolated { () -> Bool in
                // By key position, so the shortcuts also work while a Korean (or other non-Latin) input source is on
                guard let key = (KeyLayout.asciiCharacter(keyCode: event.keyCode)
                                 ?? event.charactersIgnoringModifiers)?.lowercased() else { return false }
                return self?.handleKey(key) ?? false
            }
            return handled ? nil : event
        }
    }

    /// Single-key shortcuts (listed in the View menu). Returns false for keys the app does not use.
    private func handleKey(_ key: String) -> Bool {
        switch key {
        case " ": fgEnabled.toggle()
        case "d": detailEnabled.toggle()
        case "f": toggleFullScreen()
        case "m": midFixEnabled.toggle()
        case "h": showPanel.toggle()
        case "i": showStats.toggle()
        case "p": showFps.toggle()
        case "o": openFilePanel()
        case "s": syphonEnabled.toggle()
        default: return false
        }
        return true
    }

    /// The status line shown in the window until the first frame arrives
    private func waitingLine(status: String) -> String {
        guard source != nil else {
            return loc("No input — [H] settings · [O] open a video file", "입력 없음 — [H] 설정 · [O] 영상 파일 열기")
        }
        let first = loc("Waiting for the picture from \(sourceName)", "\(sourceName)에서 화면을 기다리는 중")
        return status.isEmpty ? first : first + "\n" + status
    }

    private func tick() {
        let now = CACurrentMediaTime()
        hideIdleCursor(now)
        let dt = max(now - lastTick, 0.001)
        lastTick = now
        let s = pipeline.snapshot()
        if !hasPicture { waitingText = waitingLine(status: s.status) }
        let inHz = Double(s.input) / dt
        let uniq = Double(s.unique) / dt
        let outReal = Double(presentedReal) / dt
        let outMid = Double(presentedMid) / dt
        presentedReal = 0
        presentedMid = 0
        let ticks = view?.linkTicks ?? 0
        let vsyncHz = Double(ticks - lastLinkTicks) / dt
        lastLinkTicks = ticks
        let occluded = !(view?.window?.occlusionState.contains(.visible) ?? false)
        let sy = syphon?.snapshot()
        let syFps = Double(sy?.published ?? 0) / dt
        func f1(_ v: Double) -> String { String(format: "%.1f", v) }
        func ms(_ v: Double) -> String { String(format: "%.1fms", v * 1000) }
        let off = loc("off", "꺼짐")
        var syText = off
        if let out = syphon, let sy {
            syText = "Syphon \(out.width)x\(out.height) · " + (sy.hasClients
                ? loc("sending \(f1(syFps)) fps (OBS connected)", "\(f1(syFps))fps 보냄(OBS 연결됨)")
                : loc("no receiver", "받는 곳 없음"))
        }
        let errors = s.interpErrors > 0 ? loc(" · skipped errors \(s.interpErrors)", " · 넘긴 오류 \(s.interpErrors)") : ""
        let fixes = midFixEnabled
            ? loc("scene cuts \(s.fixCuts) · text \(s.fixPixels) (pans \(s.fixTrans) · markers \(s.fixMarks) · moving text \(s.fixTexts) · subtitle changes \(s.fixSwitch))",
                  "장면 전환 \(s.fixCuts) · 글자 \(s.fixPixels)(화면 이동 \(s.fixTrans) · 표시 \(s.fixMarks) · 글자 이동 \(s.fixTexts) · 자막 바뀜 \(s.fixSwitch))")
            : off
        let edges = loc(" · edge rows \(s.fixEdges)", " · 가장자리 줄 \(s.fixEdges)")
        if L10n.korean {
            statsText = """
            입력  \(sourceName) · \(s.sourceSize) · \(f1(inHz))Hz · 고유 \(f1(uniq))fps
            보간  \(fgEnabled ? s.interpSize : off) · \(ms(s.interpP50)) (95% \(ms(s.interpP95))) · 지연 \(ms(s.delay))\(errors)
            화면  \(f1(outReal + outMid))fps (진짜 \(f1(outReal)) + 사이 \(f1(outMid))) · 늦은 사이 \(s.lateMids) · 버림 \(s.drops)
            고침  \(fixes)\(edges)
            OBS  \(syText)
            \(s.status.isEmpty ? " " : s.status)
            [스페이스] 보간 · [D] 선명 합성 · [M] 사이 고침 · [S] OBS 내보내기 · [F] 전체 화면 · [H] 설정 · [I] 정보 · [P] fps · [O] 파일
            """
        } else {
            statsText = """
            Input   \(sourceName) · \(s.sourceSize) · \(f1(inHz)) Hz · unique \(f1(uniq)) fps
            Interp  \(fgEnabled ? s.interpSize : off) · \(ms(s.interpP50)) (p95 \(ms(s.interpP95))) · delay \(ms(s.delay))\(errors)
            Window  \(f1(outReal + outMid)) fps (real \(f1(outReal)) + in-between \(f1(outMid))) · late \(s.lateMids) · dropped \(s.drops)
            Repair  \(fixes)\(edges)
            OBS     \(syText)
            \(s.status.isEmpty ? " " : s.status)
            [Space] interpolation · [D] detail · [M] repair · [S] OBS output · [F] full screen · [H] settings · [I] info · [P] fps · [O] file
            """
        }
        let shown = (sy?.hasClients ?? false) ? syFps : outReal + outMid
        fpsText = String(format: "%.0ffps", shown)
        fpsLevel = shown >= 57.5 ? 2 : (shown >= 45 ? 1 : 0)
        if let h = logHandle {
            let row: [String: Any] = [
                "t": now - startTime, "fg": fgEnabled, "detail": detailEnabled,
                "input_hz": inHz, "unique_fps": uniq, "out_fps": outReal + outMid,
                "out_real": outReal, "out_mid": outMid,
                "interp_p50_ms": s.interpP50 * 1000, "interp_p95_ms": s.interpP95 * 1000,
                "delay_ms": s.delay * 1000, "late_mids": s.lateMids, "drops": s.drops,
                "late_shown": s.lateShown, "catch_ups": s.catchUps,
                "fullscreen": view?.window?.styleMask.contains(.fullScreen) ?? false, "app_active": NSApp.isActive,
                "cursor_hidden": cursorHidden, "mouse_idle_s": (now - lastMouseMove).rounded(),
                "source_size": s.sourceSize, "interp_size": s.interpSize, "size_choice": s.sizeChoice,
                "status": s.status, "vsync_hz": vsyncHz, "occluded": occluded,
                "syphon": syphon != nil, "syphon_fps": syFps, "syphon_clients": sy?.hasClients ?? false,
                "interp_errors": s.interpErrors, "mach_ports": machPortCount(),
                "midfix": midFixEnabled, "fix_cut": s.fixCuts, "fix_px": s.fixPixels, "fix_trans": s.fixTrans,
                "fix_mark": s.fixMarks, "fix_text": s.fixTexts, "fix_sw": s.fixSwitch, "fix_edge": s.fixEdges,
            ]
            if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
                h.write(data)
                h.write("\n".data(using: .utf8)!)
            }
        }
        if let q = options.autoquit, now - startTime >= q {
            try? logHandle?.close()
            NSApp.terminate(nil)
        }
    }
}

extension AppModel {
    /// Called from tick (every 0.5 s). Hides the cursor only while the app is active and the window is full screen.
    /// Hiding once and only remembering it left the cursor visible whenever something else showed it again (switching
    /// apps, screen updates, Universal Control) until the mouse moved. Now hide/unhide calls are kept in pairs, and
    /// while the mouse stays still the cursor is hidden again on every tick.
    func hideIdleCursor(_ now: Double) {
        let mouse = NSEvent.mouseLocation
        if mouse != lastMouse {
            lastMouse = mouse
            lastMouseMove = now
            if cursorHidden {
                NSCursor.unhide()
                cursorHidden = false
            }
            return
        }
        let fullscreen = view?.window?.styleMask.contains(.fullScreen) ?? false
        let want = fullscreen && NSApp.isActive && now - lastMouseMove >= 2.0
        if want && !cursorHidden {
            NSCursor.hide()
            cursorHidden = true
        } else if !want && cursorHidden {
            NSCursor.unhide()
            cursorHidden = false
        }
        if want { NSCursor.setHiddenUntilMouseMoves(true) }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            MetalViewRepresentable(model: model)
                .ignoresSafeArea()
            if !model.hasPicture {
                Text(model.waitingText)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            if model.showStats {
                Text(model.statsText)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(8)
                    .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
                    .padding(10)
                    // bottom right, where it covers the least of a typical game HUD
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .allowsHitTesting(false)
            }
            if model.showFps && !model.showPanel {
                // Drawn in the window only (not part of the Syphon picture sent to OBS)
                Text(model.fpsText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(model.fpsLevel == 2 ? Color.green : (model.fpsLevel == 1 ? Color.yellow : Color.red))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .allowsHitTesting(false)
            }
            if model.showPanel {
                ControlPanel()
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
        .background(Color.black)
    }
}

struct ControlPanel: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(loc("Settings", "설정")).font(.headline)
            Picker(loc("Capture", "캡처"), selection: $model.selectedVideo) {
                Text(loc("None", "없음")).tag("")
                ForEach(model.videoDevices, id: \.uniqueID) { d in Text(d.localizedName).tag(d.uniqueID) }
            }
            .onChange(of: model.selectedVideo) { _, newValue in
                if !newValue.isEmpty { model.startCapture() }
            }
            Picker(loc("Audio", "소리"), selection: $model.selectedAudio) {
                Text(loc("Do not play", "재생하지 않음")).tag("")
                ForEach(model.audioDevices, id: \.uniqueID) { d in Text(d.localizedName).tag(d.uniqueID) }
            }
            .onChange(of: model.selectedAudio) { _, _ in
                if !model.selectedVideo.isEmpty { model.startCapture() }
            }
            HStack {
                Button(loc("Open Video File…", "영상 파일 열기…")) { model.openFilePanel() }
                Button(loc("Refresh Devices", "장치 새로 고침")) { model.refreshDevices() }
            }
            Divider()
            Toggle(loc("Make 60 fps with interpolation", "보간으로 60fps 만들기"), isOn: $model.fgEnabled)
            Toggle(loc("Detail composite (static areas at source resolution)", "선명 합성(멈춘 곳은 원래 해상도)"),
                   isOn: $model.detailEnabled)
            Toggle(loc("Repair in-between frames (scene cuts, on-screen text)", "사이 프레임 고침(장면 전환·화면 글자)"),
                   isOn: $model.midFixEnabled)
            Toggle(loc("Send to OBS (Syphon 1920x1080, independent of window size)",
                       "OBS로 내보내기(Syphon 1920x1080, 창 크기와 상관없음)"), isOn: $model.syphonEnabled)
            Picker(loc("Max interpolation size", "보간 해상도 상한"), selection: $model.maxInterpHeight) {
                Text("1080p").tag(1080)
                Text("900p").tag(900)
                Text("720p").tag(720)
                Text("540p").tag(540)
            }
            if !model.message.isEmpty {
                Text(model.message).font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text(loc("Turn off HDCP and HDR on the console, and set the capture card to 60 Hz.",
                     "콘솔 설정에서 HDCP와 HDR을 끄고, 캡처보드는 60Hz로 둡니다."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }
}
