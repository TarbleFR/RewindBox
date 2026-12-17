import CoreGraphics
import CoreVideo
import Foundation
import Metal
import UIKit

/// Retains ownership of a pooled IOSurface `CVPixelBuffer` while Vision OCR reads it,
/// releasing the slot back to `RBTranslationMetalCapture` automatically on deinit so the GPU
/// never overwrites pixels currently being decoded on a background thread.
internal final class RBTranslationBufferLease: @unchecked Sendable {
    private let lock = NSLock()
    private var releaseAction: (@Sendable () -> Void)?

    init(_ releaseAction: @escaping @Sendable () -> Void) {
        self.releaseAction = releaseAction
    }

    func releaseNow() {
        let action: (@Sendable () -> Void)? = lock.withLock {
            let fn = releaseAction
            releaseAction = nil
            return fn
        }
        action?()
    }

    deinit {
        releaseNow()
    }
}

/// Wrapper allowing a retained `CVPixelBuffer` or `CGImage` frame to cross concurrency boundaries safely.
/// The underlying pixel buffer is immutable while owned by the OCR pipeline.
public struct RBTranslationCapturedFrame: @unchecked Sendable {
    public enum Payload {
        case pixelBuffer(CVPixelBuffer)
        case cgImage(CGImage)
    }

    public let payload: Payload
    public let screens: [RBTranslationScreenRegion]
    public let verticallyFlipped: Bool
    public let capturedAtUptime: TimeInterval
    public let forceRefresh: Bool
    public let visualProfile: RBTranslationVisualProfile
    private let bufferLease: RBTranslationBufferLease?

    public init(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool = false,
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        forceRefresh: Bool = false,
        visualProfile: RBTranslationVisualProfile? = nil
    ) {
        self.payload = .pixelBuffer(pixelBuffer)
        self.screens = screens.isEmpty ? [.fullScreen] : screens
        self.verticallyFlipped = verticallyFlipped
        self.capturedAtUptime = capturedAtUptime
        self.forceRefresh = forceRefresh
        self.visualProfile = visualProfile ?? RBTranslationVisualProfile.infer(
            nativeWidth: CVPixelBufferGetWidth(pixelBuffer),
            nativeHeight: CVPixelBufferGetHeight(pixelBuffer)
        )
        self.bufferLease = nil
    }

    internal init(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool,
        capturedAtUptime: TimeInterval,
        forceRefresh: Bool,
        visualProfile: RBTranslationVisualProfile,
        bufferLease: RBTranslationBufferLease?
    ) {
        self.payload = .pixelBuffer(pixelBuffer)
        self.screens = screens.isEmpty ? [.fullScreen] : screens
        self.verticallyFlipped = verticallyFlipped
        self.capturedAtUptime = capturedAtUptime
        self.forceRefresh = forceRefresh
        self.visualProfile = visualProfile
        self.bufferLease = bufferLease
    }

    public init(
        cgImage: CGImage,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool = false,
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        forceRefresh: Bool = false,
        visualProfile: RBTranslationVisualProfile? = nil
    ) {
        self.payload = .cgImage(cgImage)
        self.screens = screens.isEmpty ? [.fullScreen] : screens
        self.verticallyFlipped = verticallyFlipped
        self.capturedAtUptime = capturedAtUptime
        self.forceRefresh = forceRefresh
        self.visualProfile = visualProfile ?? RBTranslationVisualProfile.infer(
            nativeWidth: cgImage.width,
            nativeHeight: cgImage.height
        )
        self.bufferLease = nil
    }
}

private struct RBTranslationShaderUniforms {
    var cropOriginX: Float
    var cropOriginY: Float
    var cropSizeW: Float
    var cropSizeH: Float
    var srcTexW: Float
    var srcTexH: Float
    var flipped: UInt32
    var bicubicUpscale: UInt32
}

/// Non-blocking Apple UMA Metal texture capture pipeline writing directly into a reusable
/// IOSurface-backed opaque BGRA8 `CVPixelBuffer` via a lightweight inline Metal render pass.
///
/// Key properties:
/// - Supports EVERY Metal pixel format used by RewindBox cores: `B5G6R5Unorm` (DeSmuME/SNES/GBA/MD/PS1),
///   `BGR5A1Unorm`, `BGRA8Unorm` (including `RETRO_PIXEL_FORMAT_XRGB8888` with alpha = 0),
///   `BGRA8Unorm_srgb`, `RGBA8Unorm`, `RGB10A2Unorm`, `BGR10A2Unorm`, and `RGBA16Float`.
/// - Forces `alpha = 1.0h` so zero-alpha XRGB8888 frames never appear transparent/black to Vision OCR.
/// - Crops tightly to the active screen union (eliminating unused upload-texture padding) and
///   cleanly upscales low-resolution retro consoles (e.g. 256×224 SNES → 768×672) so 8×8 pixel fonts
///   reach Apple Vision's optimal glyph-height sweet spot, while capping HD consoles at `maxDimension`.
/// - Resolves `verticallyFlipped` (OpenGL cores) directly in shader UV so the captured `CVPixelBuffer`
///   is always upright with exact top-left `(0, 0)` orientation.
/// - Zero GPU allocations when translation is disabled; `releaseResources()` frees all state immediately.
public final class RBTranslationMetalCapture: @unchecked Sendable {
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct RBTranslationVertexOut {
        float4 position [[position]];
        float2 uv;
    };

    struct RBTranslationUniforms {
        float2 cropOrigin;
        float2 cropSize;
        float2 srcTexSize;
        uint flipped;
        uint bicubicUpscale;
    };

    inline float4 rb_catmull_rom(float f) {
        float f2 = f * f;
        float f3 = f2 * f;
        return float4(
            -0.5 * f + f2 - 0.5 * f3,
            1.0 - 2.5 * f2 + 1.5 * f3,
            0.5 * f + 2.0 * f2 - 1.5 * f3,
            -0.5 * f2 + 0.5 * f3
        );
    }

    vertex RBTranslationVertexOut rb_translation_vs(uint vid [[vertex_id]]) {
        float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uv[3]  = { float2(0.0, 1.0),   float2(2.0, 1.0),  float2(0.0, -1.0) };
        RBTranslationVertexOut out;
        out.position = float4(pos[vid], 0.0, 1.0);
        out.uv = uv[vid];
        return out;
    }

    fragment half4 rb_translation_fs(
        RBTranslationVertexOut in [[stage_in]],
        texture2d<half> src [[texture(0)]],
        sampler samp [[sampler(0)]],
        constant RBTranslationUniforms &u [[buffer(0)]]
    ) {
        float2 st = clamp(in.uv, 0.0, 1.0);
        float uCoord = u.cropOrigin.x + st.x * u.cropSize.x;
        float vCoord = (u.flipped != 0u)
            ? (u.cropOrigin.y + (1.0 - st.y) * u.cropSize.y)
            : (u.cropOrigin.y + st.y * u.cropSize.y);
        float2 uv = float2(uCoord, vCoord);
        if (u.bicubicUpscale != 0u && u.srcTexSize.x > 4.0 && u.srcTexSize.y > 4.0) {
            // Sharp interpolating Catmull-Rom (B=0, C=0.5) 16-tap bicubic upscale: converts jagged
            // 8x8 / 16x8 retro bitmap glyphs into crisp antialiased strokes (w(0)=1, w(±1)=0)
            // without Mitchell low-pass blur on thin 1px 2D/3D text.
            float2 invSize = 1.0 / u.srcTexSize;
            float2 halfTexel = 0.5 * invSize;
            float2 minUV = u.cropOrigin + halfTexel;
            float2 maxUV = max(minUV, u.cropOrigin + u.cropSize - halfTexel);

            float2 texel = uv * u.srcTexSize - 0.5;
            float2 base = floor(texel);
            float2 f = texel - base;
            float4 wx = rb_catmull_rom(f.x);
            float4 wy = rb_catmull_rom(f.y);

            half3 accum = half3(0.0);
            for (int j = -1; j <= 2; ++j) {
                float wyj = wy[j + 1];
                float sampleV = clamp((base.y + float(j) + 0.5) * invSize.y, minUV.y, maxUV.y);
                half3 rowColor = half3(0.0);
                for (int i = -1; i <= 2; ++i) {
                    float wxi = wx[i + 1];
                    float sampleU = clamp((base.x + float(i) + 0.5) * invSize.x, minUV.x, maxUV.x);
                    rowColor += src.sample(samp, float2(sampleU, sampleV)).rgb * half(wxi);
                }
                accum += rowColor * half(wyj);
            }
            return half4(clamp(accum, half3(0.0), half3(1.0)), half(1.0));
        }
        half4 color = src.sample(samp, uv);
        return half4(color.rgb, half(1.0));
    }
    """

    private final class PoolSlot {
        let id: Int
        let buffer: CVPixelBuffer
        let metalTexture: CVMetalTexture
        let width: Int
        let height: Int
        var inUse: Bool = false
        var retired: Bool = false

        init(id: Int, buffer: CVPixelBuffer, metalTexture: CVMetalTexture, width: Int, height: Int) {
            self.id = id
            self.buffer = buffer
            self.metalTexture = metalTexture
            self.width = width
            self.height = height
        }
    }

    private let lock = NSLock()
    private let minDimension: Int
    private let maxDimension: Int
    private let maxPoolSlots: Int = 3
    private var device: (any MTLDevice)?
    private var commandQueue: (any MTLCommandQueue)?
    private var pipelineState: (any MTLRenderPipelineState)?
    private var linearSampler: (any MTLSamplerState)?
    private var textureCache: CVMetalTextureCache?
    private var poolSlots: [PoolSlot] = []
    private var nextSlotID: Int = 1
    private var gpuBlitInFlight: Bool = false

    public init(minDimension: Int = 768, maxDimension: Int = 1024) {
        let clampedMax = max(256, maxDimension)
        self.maxDimension = clampedMax
        self.minDimension = min(clampedMax, max(0, minDimension))
    }

    /// Computes even dimensions capped at `maxDimension` while preserving aspect ratio
    /// (backward-compatible helper without minimum upscale).
    public static func targetDimensions(sourceWidth: Int, sourceHeight: Int, maxDimension: Int) -> (width: Int, height: Int) {
        targetDimensions(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            minDimension: 0,
            maxDimension: maxDimension
        )
    }

    /// Computes optimal OCR even dimensions:
    /// - Corrects anamorphic 240p double-width retro modes (SNES Mode 5 Hi-Res 512×224,
    ///   PS1/N64 640×240, Saturn 704×240, PC Engine 512×240) where pixels are 1:2 half-width
    ///   so retro glyphs recover true 4:3 proportions instead of being squashed to half height.
    ///   True 16:9 / 3:2 handhelds (PSP 480×272, 3DS 400×240, GBA 240×160, DS 256×192) and HD
    ///   consoles (`sourceHeight > 288`) are never height-doubled.
    /// - Upscales low-resolution retro frames (up to 4×) so 8×8 pixel fonts become crisp ~24px
    ///   glyphs for Apple Vision, and downscales HD frames to `maxDimension`.
    public static func targetDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        minDimension: Int,
        maxDimension: Int
    ) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (0, 0) }
        let isAnamorphic240p = sourceHeight <= 288
            && (Double(sourceWidth) / Double(sourceHeight)) >= 1.95
        let logicalWidth = sourceWidth
        let logicalHeight = isAnamorphic240p ? (sourceHeight * 2) : sourceHeight

        let longest = max(logicalWidth, logicalHeight)
        if longest > maxDimension {
            let scale = Double(maxDimension) / Double(longest)
            let w = max(2, Int((Double(logicalWidth) * scale).rounded()) & ~1)
            let h = max(2, Int((Double(logicalHeight) * scale).rounded()) & ~1)
            return (w, h)
        }
        if minDimension > 0 && longest < minDimension {
            let desired = Double(minDimension) / Double(longest)
            let maxAllowed = min(4.0, Double(maxDimension) / Double(longest))
            let scale = min(desired, maxAllowed)
            let w = max(2, Int((Double(logicalWidth) * scale).rounded()) & ~1)
            let h = max(2, Int((Double(logicalHeight) * scale).rounded()) & ~1)
            return (w, h)
        }
        return (max(2, logicalWidth & ~1), max(2, logicalHeight & ~1))
    }

    /// Computes the union crop of active screen regions inside `[0, 1] × [0, 1]` and remaps
    /// each screen's `sourceRect` relative to that crop.
    public static func computeActiveCrop(
        for screens: [RBTranslationScreenRegion]
    ) -> (crop: CGRect, remappedScreens: [RBTranslationScreenRegion]) {
        let active = screens.isEmpty ? [.fullScreen] : screens
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        var unionRect = CGRect.null
        for screen in active {
            let clamped = screen.sourceRect.intersection(unit)
            if !clamped.isNull && clamped.width > 0.001 && clamped.height > 0.001 {
                unionRect = unionRect.isNull ? clamped : unionRect.union(clamped)
            }
        }
        guard !unionRect.isNull, unionRect.width > 0.001, unionRect.height > 0.001 else {
            return (unit, active)
        }

        let remapped = active.map { screen -> RBTranslationScreenRegion in
            let s = screen.sourceRect.intersection(unit)
            guard !s.isNull, s.width > 0.001, s.height > 0.001 else { return screen }
            let rx = min(max((s.minX - unionRect.minX) / unionRect.width, 0.0), 1.0)
            let ry = min(max((s.minY - unionRect.minY) / unionRect.height, 0.0), 1.0)
            let rw = min(max(s.width / unionRect.width, 0.01), 1.0 - rx)
            let rh = min(max(s.height / unionRect.height, 0.01), 1.0 - ry)
            return RBTranslationScreenRegion(
                screenIndex: screen.screenIndex,
                sourceRect: CGRect(x: rx, y: ry, width: rw, height: rh),
                outputRect: screen.outputRect,
                rotationSteps: screen.rotationSteps
            )
        }
        return (unionRect, remapped)
    }

    /// Releases command queue, render pipeline, Metal texture cache, and idle IOSurface buffers immediately.
    public func releaseResources() {
        lock.withLock {
            commandQueue = nil
            pipelineState = nil
            linearSampler = nil
            for slot in poolSlots {
                slot.retired = true
            }
            poolSlots.removeAll { !$0.inUse }
            textureCache = nil
            device = nil
            gpuBlitInFlight = false
        }
    }

    /// Number of currently leased IOSurface pool slots (for deterministic concurrency tests).
    internal var activeLeaseCountForTesting: Int {
        lock.withLock {
            poolSlots.filter(\.inUse).count
        }
    }

    private func releaseSlot(id slotID: Int) {
        lock.withLock {
            guard let idx = poolSlots.firstIndex(where: { $0.id == slotID }) else { return }
            poolSlots[idx].inUse = false
            if poolSlots[idx].retired {
                poolSlots.remove(at: idx)
            }
        }
    }

    /// Schedules an asynchronous GPU format-convert/crop/scale of `texture` into a leased unified-memory
    /// IOSurface BGRA8 `CVPixelBuffer` (always upright, always opaque `alpha = 1`, zero GPU-vs-Vision race).
    public func captureAsync(
        texture: any MTLTexture,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool = false,
        forceRefresh: Bool,
        completion: @escaping @Sendable (RBTranslationCapturedFrame) -> Void
    ) {
        let srcW = texture.width
        let srcH = texture.height
        guard srcW >= 16, srcH >= 16 else { return }
        guard texture.usage.contains(.shaderRead) else { return }

        let (cropRect, remappedScreens) = Self.computeActiveCrop(for: screens)
        let effW = max(16, Int((Double(srcW) * Double(cropRect.width)).rounded()))
        let effH = max(16, Int((Double(srcH) * Double(cropRect.height)).rounded()))

        let (dstW, dstH) = Self.targetDimensions(
            sourceWidth: effW,
            sourceHeight: effH,
            minDimension: minDimension,
            maxDimension: maxDimension
        )
        guard dstW >= 16, dstH >= 16 else { return }

        let prepared: (
            queue: any MTLCommandQueue,
            pipeline: any MTLRenderPipelineState,
            sampler: any MTLSamplerState,
            dstTexture: any MTLTexture,
            buffer: CVPixelBuffer,
            slotID: Int
        )? = lock.withLock {
            guard !gpuBlitInFlight else { return nil }
            let texDevice = texture.device

            if device == nil || device?.registryID != texDevice.registryID {
                device = texDevice
                commandQueue = texDevice.makeCommandQueue()
                pipelineState = Self.makePipelineState(device: texDevice)
                linearSampler = Self.makeLinearSampler(device: texDevice)
                for slot in poolSlots {
                    slot.retired = true
                }
                poolSlots.removeAll { !$0.inUse }
                var cache: CVMetalTextureCache?
                CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, texDevice, nil, &cache)
                textureCache = cache
            }

            guard let queue = commandQueue,
                  let pipeline = pipelineState,
                  let sampler = linearSampler,
                  let cache = textureCache
            else {
                return nil
            }

            // Retire stale-dimension slots cleanly without touching any slot still read by Vision.
            for slot in poolSlots where slot.width != dstW || slot.height != dstH {
                slot.retired = true
            }
            poolSlots.removeAll { $0.retired && !$0.inUse }

            var chosenSlot = poolSlots.first {
                !$0.inUse && !$0.retired && $0.width == dstW && $0.height == dstH
            }
            if chosenSlot == nil {
                let matchingSlots = poolSlots.filter { !$0.retired && $0.width == dstW && $0.height == dstH }
                guard matchingSlots.count < maxPoolSlots else {
                    // All pool buffers are actively held by Vision OCR — skip this frame rather than tearing pixels.
                    return nil
                }
                guard let newBuffer = Self.makeIOSurfacePixelBuffer(width: dstW, height: dstH) else {
                    return nil
                }
                let usage = MTLTextureUsage.renderTarget.rawValue | MTLTextureUsage.shaderRead.rawValue
                let textureAttributes: [CFString: Any] = [
                    kCVMetalTextureUsage: NSNumber(value: usage),
                ]
                var cvMetalTex: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault,
                    cache,
                    newBuffer,
                    textureAttributes as CFDictionary,
                    .bgra8Unorm,
                    dstW,
                    dstH,
                    0,
                    &cvMetalTex
                )
                guard status == kCVReturnSuccess, let cvMetalTex else {
                    return nil
                }
                let slot = PoolSlot(
                    id: nextSlotID,
                    buffer: newBuffer,
                    metalTexture: cvMetalTex,
                    width: dstW,
                    height: dstH
                )
                nextSlotID &+= 1
                poolSlots.append(slot)
                chosenSlot = slot
            }

            guard let slot = chosenSlot,
                  let dstTexture = CVMetalTextureGetTexture(slot.metalTexture)
            else {
                return nil
            }
            slot.inUse = true
            gpuBlitInFlight = true
            return (queue, pipeline, sampler, dstTexture, slot.buffer, slot.id)
        }

        guard let prepared else { return }
        let slotID = prepared.slotID
        let lease = RBTranslationBufferLease { [weak self] in
            self?.releaseSlot(id: slotID)
        }

        guard let commandBuffer = prepared.queue.makeCommandBuffer() else {
            lock.withLock { gpuBlitInFlight = false }
            lease.releaseNow()
            return
        }

        let passDescriptor = MTLRenderPassDescriptor()
        passDescriptor.colorAttachments[0].texture = prepared.dstTexture
        passDescriptor.colorAttachments[0].loadAction = .dontCare
        passDescriptor.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
            lock.withLock { gpuBlitInFlight = false }
            lease.releaseNow()
            return
        }

        encoder.setViewport(
            MTLViewport(
                originX: 0,
                originY: 0,
                width: Double(dstW),
                height: Double(dstH),
                znear: 0,
                zfar: 1
            )
        )
        encoder.setRenderPipelineState(prepared.pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentSamplerState(prepared.sampler, index: 0)
        let useBicubicUpscale = (dstW > effW || dstH > effH)
        var uniforms = RBTranslationShaderUniforms(
            cropOriginX: Float(cropRect.origin.x),
            cropOriginY: Float(cropRect.origin.y),
            cropSizeW: Float(cropRect.size.width),
            cropSizeH: Float(cropRect.size.height),
            srcTexW: Float(srcW),
            srcTexH: Float(srcH),
            flipped: verticallyFlipped ? 1 : 0,
            bicubicUpscale: useBicubicUpscale ? 1 : 0
        )
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<RBTranslationShaderUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()

        let capturedAt = ProcessInfo.processInfo.systemUptime
        let inferredProfile = RBTranslationVisualProfile.infer(nativeWidth: effW, nativeHeight: effH)
        // Vertical flip and active crop are already baked upright into the BGRA8 IOSurface buffer.
        let frame = RBTranslationCapturedFrame(
            pixelBuffer: prepared.buffer,
            screens: remappedScreens,
            verticallyFlipped: false,
            capturedAtUptime: capturedAt,
            forceRefresh: forceRefresh,
            visualProfile: inferredProfile,
            bufferLease: lease
        )

        commandBuffer.addCompletedHandler { [weak self] cb in
            self?.lock.withLock {
                self?.gpuBlitInFlight = false
            }
            guard cb.status == .completed else { return }
            completion(frame)
        }
        commandBuffer.commit()
    }

    private static func makePipelineState(device: any MTLDevice) -> (any MTLRenderPipelineState)? {
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let vs = library.makeFunction(name: "rb_translation_vs"),
              let fs = library.makeFunction(name: "rb_translation_fs")
        else {
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vs
        desc.fragmentFunction = fs
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    private static func makeLinearSampler(device: any MTLDevice) -> (any MTLSamplerState)? {
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.mipFilter = .notMipmapped
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: desc)
    }

    public static func makeIOSurfacePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        return status == kCVReturnSuccess ? pixelBuffer : nil
    }

    /// Resolves the deepest isolated game render view strictly BELOW RewindTranslation overlays and
    /// quick buttons so fallback `drawHierarchy` capture can NEVER re-read translated bubbles or UI chrome.
    @MainActor
    public static func resolveIsolatedRenderView(
        from candidate: UIView,
        excluding excludedViews: [UIView] = []
    ) -> UIView? {
        func isOrInsideExcluded(_ view: UIView) -> Bool {
            if view is RBTranslationOverlayView || view is RBTranslationQuickTriggerButton {
                return true
            }
            return excludedViews.contains { excluded in
                view === excluded || view.isDescendant(of: excluded)
            }
        }

        func containsAnyExcluded(_ view: UIView) -> Bool {
            if isOrInsideExcluded(view) { return true }
            if excludedViews.contains(where: { $0.isDescendant(of: view) }) {
                return true
            }
            for sub in view.subviews {
                if containsAnyExcluded(sub) { return true }
            }
            return false
        }

        guard !isOrInsideExcluded(candidate) else { return nil }
        if candidate.layer is CAMetalLayer, !containsAnyExcluded(candidate) {
            return candidate
        }
        // Prefer an isolated Metal child view when a bridge passed a parent container view.
        var queue: [(UIView, Int)] = candidate.subviews.map { ($0, 1) }
        while !queue.isEmpty {
            let (view, depth) = queue.removeFirst()
            if isOrInsideExcluded(view) { continue }
            if view.layer is CAMetalLayer, !containsAnyExcluded(view) {
                return view
            }
            if depth < 3 {
                queue.append(contentsOf: view.subviews.map { ($0, depth + 1) })
            }
        }
        // Refuse to snapshot a container that actively holds our translation overlay or buttons.
        guard !containsAnyExcluded(candidate) else { return nil }
        return candidate
    }

    /// Computes pixel dimensions for `captureIsolatedRenderView`, clamping the longest edge to
    /// `maxDimension` and gently restoring vertical height on ultra-wide stretched viewports
    /// (`width / height > 1.85`, e.g. 19.5:9 fullscreen-stretched retro games on iPhone) down to
    /// `1.60:1` so horizontally squashed pixel glyphs recover crisp proportions for Apple Vision.
    /// Normalized `[0, 1] × [0, 1]` coordinates remain invariant under uniform X/Y scaling.
    public static func isolatedCaptureDimensions(
        boundsSize: CGSize,
        nativeScale: CGFloat,
        maxDimension: Int = 1024
    ) -> (width: Int, height: Int) {
        guard boundsSize.width >= 16, boundsSize.height >= 16 else { return (0, 0) }
        let clampedMax = max(256, maxDimension)
        let longestPoints = max(boundsSize.width, boundsSize.height)
        let scale = max(0.5, min(max(1.0, nativeScale), max(1.0, CGFloat(clampedMax) / longestPoints)))
        var dstW = boundsSize.width * scale
        var dstH = boundsSize.height * scale
        let aspect = boundsSize.width / boundsSize.height
        if aspect > 1.85 {
            // Clamp ultra-wide stretched landscape canvas to ~1.60:1 (~1.35× vertical de-stretch on 2.17:1)
            // without touching standard 16:9 (1.78) or 4:3 (1.33) frames.
            dstH = min(CGFloat(clampedMax), max(dstH, dstW / 1.60))
        }
        let maxSide = max(dstW, dstH)
        if maxSide > CGFloat(clampedMax) {
            let down = CGFloat(clampedMax) / maxSide
            dstW *= down
            dstH *= down
        }
        let outW = max(16, Int(dstW.rounded()) & ~1)
        let outH = max(16, Int(dstH.rounded()) & ~1)
        return (outW, outH)
    }

    /// Captures an isolated game render view (strictly BELOW the translation overlay and touch controls)
    /// into a capped-resolution `CGImage` without forcing a synchronous CoreAnimation commit.
    @MainActor
    public static func captureIsolatedRenderView(
        _ renderView: UIView,
        screens: [RBTranslationScreenRegion],
        maxDimension: Int = 1024,
        forceRefresh: Bool = false,
        excluding excludedViews: [UIView] = []
    ) -> RBTranslationCapturedFrame? {
        guard let targetView = resolveIsolatedRenderView(from: renderView, excluding: excludedViews) else {
            return nil
        }
        let bounds = targetView.bounds
        guard bounds.width >= 16, bounds.height >= 16,
              targetView.window != nil,
              !targetView.isHidden,
              targetView.alpha > 0.01
        else {
            return nil
        }

        let (outW, outH) = isolatedCaptureDimensions(
            boundsSize: bounds.size,
            nativeScale: targetView.contentScaleFactor,
            maxDimension: maxDimension
        )
        guard outW >= 16, outH >= 16 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        format.preferredRange = .standard

        let targetSize = CGSize(width: outW, height: outH)
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let scaleX = targetSize.width / bounds.width
        let scaleY = targetSize.height / bounds.height
        let image = renderer.image { ctx in
            ctx.cgContext.scaleBy(x: scaleX, y: scaleY)
            targetView.drawHierarchy(in: bounds, afterScreenUpdates: false)
        }
        guard let cgImage = image.cgImage else { return nil }
        return RBTranslationCapturedFrame(
            cgImage: cgImage,
            screens: screens,
            capturedAtUptime: ProcessInfo.processInfo.systemUptime,
            forceRefresh: forceRefresh
        )
    }
}
