import AppKit
import QuartzCore
import SwiftUI

/// A view backed by a CAMetalLayer. On every display refresh (CADisplayLink) it fetches the frame due at that time
/// and draws it.
final class MetalLayerView: NSView {
    let renderer: Renderer
    weak var pipeline: Pipeline?
    var detailEnabled = true
    /// Called for every new frame drawn (main thread)
    var onPresent: ((OutFrame) -> Void)?
    /// Called when the view is attached to a window (main thread). Used to apply --fullscreen once a window exists
    var onWindow: (() -> Void)?
    private var link: CADisplayLink?
    private var lastID = -1

    init(renderer: Renderer) {
        self.renderer = renderer
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = renderer.device
        l.pixelFormat = .bgra8Unorm
        l.framebufferOnly = true
        l.isOpaque = true
        // The window color space is sRGB. With itur_709 macOS rendered the darkest tones darker than they should be,
        // so near-black detail visible in OBS disappeared in the window. This affects only the window on this Mac,
        // not the picture sent to OBS through Syphon.
        l.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        l.maximumDrawableCount = 3
        l.backgroundColor = NSColor.black.cgColor
        return l
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        updateDrawableSize()
        let l = displayLink(target: self, selector: #selector(step(_:)))
        l.add(to: .main, forMode: .common)
        link = l
        onWindow?()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        guard let ml = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        ml.contentsScale = scale
        ml.drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        lastID = -1  // redraw on the next refresh after a size change
    }

    /// Display link callbacks (the system slows them down when the window is covered — useful when reading logs)
    private(set) var linkTicks = 0

    /// Display time of the last frame drawn (for drawing frames in order)
    private var lastTime = -Double.infinity

    @objc private func step(_ link: CADisplayLink) {
        linkTicks += 1
        guard let p = pipeline, let ml = metalLayer else { return }
        let target = link.targetTimestamp
        // First time or after a resize, draw the current frame again; otherwise draw frames in order without skipping
        let next = lastID == -1 ? p.frame(at: target) : p.nextFrame(afterTime: lastTime, at: target)
        guard let f = next, f.id != lastID else { return }
        lastID = f.id
        lastTime = f.displayTime
        renderer.draw(f, layer: ml, detail: detailEnabled)
        onPresent?(f)
    }
}

struct MetalViewRepresentable: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> NSView { model.makeView() }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
