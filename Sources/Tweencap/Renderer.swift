import CoreVideo
import Foundation
import Metal
import QuartzCore

/// Draws 420v frames into a CAMetalLayer (BT.709, aspect ratio kept).
///
/// When the in-between frame was interpolated at a lower resolution than the source, it applies "detail composite":
/// where the real frames before and after are nearly identical (static areas: minimap, text, background) it shows the
/// average of the full-resolution real frames, and where things move it shows the upscaled in-between frame.
final class Renderer {
    let device: MTLDevice
    private let queue: MTLCommandQueue
    private var cache: CVMetalTextureCache?
    private let plain: MTLRenderPipelineState
    private let composite: MTLRenderPipelineState

    /// Static-area test: luma difference (0 to 1) of the full-resolution real frames; below lo is static, above hi moves
    var stillThreshold: SIMD2<Float> = [0.012, 0.035]

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        do {
            let lib = try device.makeLibrary(source: Self.shaderSource, options: nil)
            func make(_ fragment: String) throws -> MTLRenderPipelineState {
                let d = MTLRenderPipelineDescriptor()
                d.vertexFunction = lib.makeFunction(name: "vmain")
                d.fragmentFunction = lib.makeFunction(name: fragment)
                d.colorAttachments[0].pixelFormat = .bgra8Unorm
                return try device.makeRenderPipelineState(descriptor: d)
            }
            plain = try make("fplain")
            composite = try make("fcomposite")
        } catch {
            NSLog("Tweencap shader error: \(error)")
            return nil
        }
    }

    private func planes(_ pb: CVPixelBuffer) -> (MTLTexture, MTLTexture, [CVMetalTexture])? {
        guard let cache else { return nil }
        var refs: [CVMetalTexture] = []
        func tex(_ plane: Int, _ fmt: MTLPixelFormat) -> MTLTexture? {
            let w = CVPixelBufferGetWidthOfPlane(pb, plane)
            let h = CVPixelBufferGetHeightOfPlane(pb, plane)
            var out: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, fmt, w, h, plane, &out) == kCVReturnSuccess,
                  let out, let t = CVMetalTextureGetTexture(out) else { return nil }
            refs.append(out)
            return t
        }
        guard let y = tex(0, .r8Unorm), let c = tex(1, .rg8Unorm) else { return nil }
        return (y, c, refs)
    }

    /// Draws one frame and presents it (scaled to the window by the shader).
    func draw(_ frame: OutFrame, layer: CAMetalLayer, detail useDetail: Bool) {
        guard let drawable = layer.nextDrawable(), let cb = queue.makeCommandBuffer(),
              let keep = encode(frame, target: drawable.texture, commandBuffer: cb, detail: useDetail) else { return }
        cb.present(drawable)
        cb.addCompletedHandler { _ in _ = keep }
        cb.commit()
    }

    /// Draws a frame into an offscreen texture (aspect ratio kept). `beforeCommit` adds more work to the same command
    /// buffer (the Syphon publish). With `flipY` the picture is drawn upside down.
    @discardableResult
    func render(_ frame: OutFrame, into target: MTLTexture, detail useDetail: Bool, flipY: Bool = false,
                beforeCommit: (MTLCommandBuffer) -> Void) -> Bool {
        guard let cb = queue.makeCommandBuffer(),
              let keep = encode(frame, target: target, commandBuffer: cb, detail: useDetail, flipY: flipY)
        else { return false }
        beforeCommit(cb)
        cb.addCompletedHandler { _ in _ = keep }
        cb.commit()
        return true
    }

    /// Draws the same picture as on screen at the frame's own size and returns it as a CGImage
    /// (for checks; needs no screen recording permission).
    func snapshot(_ frame: OutFrame, detail useDetail: Bool) -> CGImage? {
        let src = (useDetail ? frame.detail?.aFull : nil) ?? frame.buffer
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc), let cb = queue.makeCommandBuffer(),
              let keep = encode(frame, target: tex, commandBuffer: cb, detail: useDetail) else { return nil }
        cb.commit()
        cb.waitUntilCompleted()
        _ = keep
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { p in
            tex.getBytes(p.baseAddress!, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.itur_709)!, bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// Encodes drawing a frame into `target`. Returns the texture references used (keep them until the GPU is done).
    private func encode(_ frame: OutFrame, target: MTLTexture, commandBuffer cb: MTLCommandBuffer,
                        detail useDetail: Bool, flipY: Bool = false) -> [CVMetalTexture]? {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }

        var keep: [CVMetalTexture] = []
        let vw = Float(target.width), vh = Float(target.height)
        let detail = useDetail ? frame.detail : nil
        let sizeSource = detail?.aFull ?? frame.buffer
        let fw = Float(CVPixelBufferGetWidth(sizeSource)), fh = Float(CVPixelBufferGetHeight(sizeSource))
        let videoAspect = fw / fh, viewAspect = vw / vh
        var fit: SIMD2<Float> = videoAspect > viewAspect ? [1, viewAspect / videoAspect] : [videoAspect / viewAspect, 1]
        if flipY { fit.y = -fit.y }  // flip the quad vertically (no face culling, so winding does not matter)
        enc.setVertexBytes(&fit, length: MemoryLayout<SIMD2<Float>>.size, index: 0)

        if let d = detail, let m = planes(frame.buffer), let a = planes(d.aFull), let b = planes(d.bFull) {
            enc.setRenderPipelineState(composite)
            enc.setFragmentTexture(m.0, index: 0); enc.setFragmentTexture(m.1, index: 1)
            enc.setFragmentTexture(a.0, index: 2); enc.setFragmentTexture(a.1, index: 3)
            enc.setFragmentTexture(b.0, index: 4); enc.setFragmentTexture(b.1, index: 5)
            var thr = stillThreshold
            enc.setFragmentBytes(&thr, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
            keep = m.2 + a.2 + b.2
        } else if let m = planes(frame.buffer) {
            enc.setRenderPipelineState(plain)
            enc.setFragmentTexture(m.0, index: 0); enc.setFragmentTexture(m.1, index: 1)
            keep = m.2
        } else {
            enc.endEncoding()
            return nil
        }
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
        return keep
    }

    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 pos [[position]]; float2 uv; };

    vertex VOut vmain(uint vid [[vertex_id]], constant float2 &fit [[buffer(0)]]) {
        const float2 p[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
        const float2 t[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
        VOut o;
        o.pos = float4(p[vid] * fit, 0, 1);
        o.uv = t[vid];
        return o;
    }

    // BT.709 video-range YCbCr -> RGB
    inline float3 yuv709(float y, float2 c) {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        c = (c - 128.0 / 255.0) * (255.0 / 224.0);
        return saturate(float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x));
    }

    fragment float4 fplain(VOut in [[stage_in]],
                           texture2d<float> ty [[texture(0)]], texture2d<float> tc [[texture(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        return float4(yuv709(ty.sample(s, in.uv).r, tc.sample(s, in.uv).rg), 1.0);
    }

    fragment float4 fcomposite(VOut in [[stage_in]],
                               texture2d<float> my [[texture(0)]], texture2d<float> mc [[texture(1)]],
                               texture2d<float> ay [[texture(2)]], texture2d<float> ac [[texture(3)]],
                               texture2d<float> by [[texture(4)]], texture2d<float> bc [[texture(5)]],
                               constant float2 &thr [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        constexpr sampler sn(filter::nearest, address::clamp_to_edge);
        float3 mid = yuv709(my.sample(s, in.uv).r, mc.sample(s, in.uv).rg);
        // Motion test: largest luma difference of the full-resolution real frames over a 3x3 neighborhood
        // (3-pixel spacing). Judged on the downscaled frames, fine texture (foliage) lost its motion, was taken
        // for static, and produced double images.
        float2 px = 3.0 / float2(ay.get_width(), ay.get_height());
        float d = 0.0;
        for (int dy = -1; dy <= 1; dy++) {
            for (int dx = -1; dx <= 1; dx++) {
                float2 uv = in.uv + float2(dx, dy) * px;
                d = max(d, abs(ay.sample(sn, uv).r - by.sample(sn, uv).r));
            }
        }
        float still = 1.0 - smoothstep(thr.x, thr.y, d);
        float3 a = yuv709(ay.sample(s, in.uv).r, ac.sample(s, in.uv).rg);
        float3 b = yuv709(by.sample(s, in.uv).r, bc.sample(s, in.uv).rg);
        return float4(mix(mid, 0.5 * (a + b), still), 1.0);
    }
    """
}
