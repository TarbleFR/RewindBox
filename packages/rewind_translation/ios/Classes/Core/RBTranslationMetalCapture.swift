import CoreGraphics
import CoreVideo
import Foundation
import Metal
import MetalPerformanceShaders
import UIKit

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

    public init(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool = false,
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        forceRefresh: Bool = false
    ) {
        self.payload = .pixelBuffer(pixelBuffer)
        self.screens = screens.isEmpty ? [.fullScreen] : screens
        self.verticallyFlipped = verticallyFlipped
        self.capturedAtUptime = capturedAtUptime
        self.forceRefresh = forceRefresh
    }

    public init(
        cgImage: CGImage,
        screens: [RBTranslationScreenRegion],
        verticallyFlipped: Bool = false,
        capturedAtUptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
        forceRefresh: Bool = false
    ) {
        self.payload = .cgImage(cgImage)
        self.screens = screens.isEmpty ? [.fullScreen] : screens
        self.verticallyFlipped = verticallyFlipped
        self.capturedAtUptime = capturedAtUptime
        self.forceRefresh = forceRefresh
    }
}

/// Non-blocking Apple UMA Metal texture downscaler writing directly into a reusable
/// IOSurface-backed BGRA8 `CVPixelBuffer` via `CVMetalTextureCache` and `MPSImageBilinearScale`.
///
/// Key performance properties:
/// - Allocated lazily ONLY when translation is enabled; `releaseResources()` frees all GPU state immediately.
/// - Zero GPU-to-CPU copy on Apple Unified Memory (IOSurface shared between GPU destination texture and Vision).
/// - Uses a dedicated utility `MTLCommandQueue` and `addCompletedHandler` — NEVER blocks the game's render thread.
/// - Preserves exact top-left `(0, 0)` orientation across any source Metal texture format (BGRA8, RGBA8, 10-bit, FP16).
public final class RBTranslationMetalCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let maxDimension: Int
    private var device: (any MTLDevice)?
    private var commandQueue: (any MTLCommandQueue)?
    private var textureCache: CVMetalTextureCache?
    private var scaler: MPSImageBilinearScale?
    private var reusableBuffer: CVPixelBuffer?
    private var reusableMetalTexture: CVMetalTexture?
    private var reusableWidth: Int = 0
    private var reusableHeight: Int = 0
    private var gpuBlitInFlight: Bool = false

    public init(maxDimension: Int = 960) {
        self.maxDimension = max(256, maxDimension)
    }

    /// Computes downscaled even dimensions capped at `maxDimension` while preserving aspect ratio.
    public static func targetDimensions(sourceWidth: Int, sourceHeight: Int, maxDimension: Int) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (0, 0) }
        let longest = max(sourceWidth, sourceHeight)
        if longest <= maxDimension {
            return (max(2, sourceWidth & ~1), max(2, sourceHeight & ~1))
        }
        let scale = Double(maxDimension) / Double(longest)
        let w = max(2, Int((Double(sourceWidth) * scale).rounded()) & ~1)
        let h = max(2, Int((Double(sourceHeight) * scale).rounded()) & ~1)
        return (w, h)
    }

    /// Releases command queue, Metal texture cache, scaler, and IOSurface pixel buffer immediately.
    public func releaseResources() {
        lock.withLock {
            commandQueue = nil
            scaler = nil
            reusableMetalTexture = nil
            reusableBuffer = nil
            textureCache = nil
            device = nil
            reusableWidth = 0
            reusableHeight = 0
            gpuBlitInFlight = false
        }
    }

    /// Schedules an asynchronous GPU downscale of `texture` into the unified-memory IOSurface `CVPixelBuffer`.
    /// Returns immediately without waiting for GPU execution. Drops if a previous GPU blit is still in flight.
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

        let (dstW, dstH) = Self.targetDimensions(
            sourceWidth: srcW,
            sourceHeight: srcH,
            maxDimension: maxDimension
        )
        guard dstW >= 16, dstH >= 16 else { return }

        let prepared: (
            queue: any MTLCommandQueue,
            scaler: MPSImageBilinearScale,
            dstTexture: any MTLTexture,
            buffer: CVPixelBuffer
        )? = lock.withLock {
            guard !gpuBlitInFlight else { return nil }
            let texDevice = texture.device
            guard MPSSupportsMTLDevice(texDevice) else { return nil }

            if device == nil || device?.registryID != texDevice.registryID {
                device = texDevice
                commandQueue = texDevice.makeCommandQueue()
                scaler = MPSImageBilinearScale(device: texDevice)
                reusableMetalTexture = nil
                reusableBuffer = nil
                reusableWidth = 0
                reusableHeight = 0
                var cache: CVMetalTextureCache?
                CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, texDevice, nil, &cache)
                textureCache = cache
            }

            guard let queue = commandQueue,
                  let activeScaler = scaler,
                  let cache = textureCache
            else {
                return nil
            }

            if reusableBuffer == nil || reusableMetalTexture == nil || reusableWidth != dstW || reusableHeight != dstH {
                reusableMetalTexture = nil
                reusableBuffer = nil
                guard let newBuffer = Self.makeIOSurfacePixelBuffer(width: dstW, height: dstH) else {
                    return nil
                }
                var cvMetalTex: CVMetalTexture?
                let status = CVMetalTextureCacheCreateTextureFromImage(
                    kCFAllocatorDefault,
                    cache,
                    newBuffer,
                    nil,
                    .bgra8Unorm,
                    dstW,
                    dstH,
                    0,
                    &cvMetalTex
                )
                guard status == kCVReturnSuccess, let cvMetalTex else {
                    return nil
                }
                reusableBuffer = newBuffer
                reusableMetalTexture = cvMetalTex
                reusableWidth = dstW
                reusableHeight = dstH
            }

            guard let buffer = reusableBuffer,
                  let cvMetalTex = reusableMetalTexture,
                  let dstTexture = CVMetalTextureGetTexture(cvMetalTex)
            else {
                return nil
            }
            gpuBlitInFlight = true
            return (queue, activeScaler, dstTexture, buffer)
        }

        guard let prepared else { return }
        guard let commandBuffer = prepared.queue.makeCommandBuffer() else {
            lock.withLock { gpuBlitInFlight = false }
            return
        }

        var transform = MPSScaleTransform(
            scaleX: Double(dstW) / Double(srcW),
            scaleY: Double(dstH) / Double(srcH),
            translateX: 0.0,
            translateY: 0.0
        )
        withUnsafePointer(to: &transform) { ptr in
            prepared.scaler.scaleTransform = ptr
            prepared.scaler.encode(
                commandBuffer: commandBuffer,
                sourceTexture: texture,
                destinationTexture: prepared.dstTexture
            )
            prepared.scaler.scaleTransform = nil
        }

        let capturedAt = ProcessInfo.processInfo.systemUptime
        let frame = RBTranslationCapturedFrame(
            pixelBuffer: prepared.buffer,
            screens: screens,
            verticallyFlipped: verticallyFlipped,
            capturedAtUptime: capturedAt,
            forceRefresh: forceRefresh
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

    /// Captures an isolated game render view (strictly BELOW the translation overlay and touch controls)
    /// into a capped-resolution `CGImage` without forcing a synchronous CoreAnimation commit.
    @MainActor
    public static func captureIsolatedRenderView(
        _ renderView: UIView,
        screens: [RBTranslationScreenRegion],
        maxDimension: Int = 960,
        forceRefresh: Bool = false
    ) -> RBTranslationCapturedFrame? {
        let bounds = renderView.bounds
        guard bounds.width >= 16, bounds.height >= 16,
              renderView.window != nil,
              !renderView.isHidden,
              renderView.alpha > 0.01
        else {
            return nil
        }

        let longestPoints = max(bounds.width, bounds.height)
        let targetScale = min(1.0, CGFloat(maxDimension) / longestPoints)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(0.25, targetScale)
        format.opaque = true
        format.preferredRange = .standard

        let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
        let image = renderer.image { _ in
            renderView.drawHierarchy(in: bounds, afterScreenUpdates: false)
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
