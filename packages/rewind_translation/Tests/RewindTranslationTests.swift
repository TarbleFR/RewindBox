import CoreGraphics
import CoreVideo
import Foundation
import Metal
import UIKit
import XCTest
@testable import RewindTranslation

private final class MockGameTranslator: RBTextTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var _batchCalls: Int = 0
    private let prefix: String

    init(prefix: String = "[FR] ") {
        self.prefix = prefix
    }

    var batchCalls: Int {
        lock.withLock { _batchCalls }
    }

    func translateBatch(
        _ items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        lock.withLock { _batchCalls += 1 }
        var out: [String: String] = [:]
        for item in items {
            out[item.id] = prefix + item.text
        }
        return out
    }

    func checkAvailability(
        sourceLanguage: String?,
        targetLanguage: String
    ) async -> RBTranslationAvailabilityState {
        .installed
    }

    func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {}

    func supportedLanguageCodes() async -> [String] {
        ["fr", "en", "ja", "zh-Hans", "ko"]
    }
}

final class RewindTranslationTests: XCTestCase {
    private func makeTempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("RewindTranslationTests-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    private func renderSyntheticDialogueImage(
        lines: [String],
        size: CGSize = CGSize(width: 640, height: 360),
        background: UIColor = .black,
        foreground: UIColor = .white
    ) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { ctx in
            background.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let font = UIFont.systemFont(ofSize: 34, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: foreground,
            ]
            var y: CGFloat = 120
            for line in lines {
                (line as NSString).draw(at: CGPoint(x: 48, y: y), withAttributes: attrs)
                y += 46
            }
        }
        return image.cgImage!
    }

    func testSettingsStorePerGameOverrideAndGlobalFallback() {
        let url = makeTempURL("settings.json")
        let store = RBTranslationSettingsStore(fileURL: url)

        let defaults = store.settings(forGameId: "GAME_001")
        XCTAssertFalse(defaults.enabled)
        XCTAssertEqual(defaults.sourceLanguage, "auto")
        XCTAssertEqual(defaults.targetLanguage, "fr")
        XCTAssertTrue(defaults.continuousMode)
        XCTAssertEqual(defaults.displayStyle, .overlay)

        var gameSpecific = defaults
        gameSpecific.enabled = true
        gameSpecific.sourceLanguage = "ja"
        gameSpecific.targetLanguage = "fr"
        gameSpecific.displayStyle = .subtitles
        gameSpecific.backdropOpacity = 0.90
        store.saveSettings(gameSpecific, forGameId: "GAME_001")

        XCTAssertTrue(store.hasOverride(forGameId: "GAME_001"))
        XCTAssertFalse(store.hasOverride(forGameId: "GAME_002"))

        // Reload from disk to verify persistence.
        let reloaded = RBTranslationSettingsStore(fileURL: url)
        XCTAssertEqual(reloaded.settings(forGameId: "GAME_001"), gameSpecific)
        XCTAssertEqual(reloaded.settings(forGameId: "GAME_002"), defaults)

        reloaded.clearOverride(forGameId: "GAME_001")
        XCTAssertFalse(reloaded.hasOverride(forGameId: "GAME_001"))
        XCTAssertEqual(reloaded.settings(forGameId: "GAME_001"), defaults)
    }

    func testTwoLevelCacheMemoryAndSQLitePersistenceAndTrim() async {
        let dbURL = makeTempURL("cache.sqlite3")
        let cache = RBTranslationCache(databaseURL: dbURL, maxMemoryEntries: 64, maxDiskEntries: 256)

        let miss = await cache.lookup(sourceLanguage: "ja", targetLanguage: "fr", text: "こんにちは世界")
        XCTAssertNil(miss)

        await cache.store(
            sourceLanguage: "ja",
            targetLanguage: "fr",
            sourceText: "こんにちは   世界",
            translatedText: "Bonjour le monde"
        )

        // Memory hit with whitespace normalization.
        let memHit = await cache.lookup(sourceLanguage: "ja", targetLanguage: "fr", text: " こんにちは\n世界 ")
        XCTAssertEqual(memHit, "Bonjour le monde")

        // Evict all memory, verify SQLite disk hit.
        await cache.trimMemory(keepFraction: 0.0)
        let afterTrimStats = await cache.stats()
        XCTAssertEqual(afterTrimStats.memoryCount, 0)

        let diskHit = await cache.lookup(sourceLanguage: "ja", targetLanguage: "fr", text: "こんにちは 世界")
        XCTAssertEqual(diskHit, "Bonjour le monde")

        // Verify persistence across a brand-new instance pointing to the same SQLite file.
        let reopened = RBTranslationCache(databaseURL: dbURL, maxMemoryEntries: 64, maxDiskEntries: 256)
        let reopenedHit = await reopened.lookup(sourceLanguage: "ja", targetLanguage: "fr", text: "こんにちは 世界")
        XCTAssertEqual(reopenedHit, "Bonjour le monde")

        await reopened.clearAll()
        let clearedHit = await reopened.lookup(sourceLanguage: "ja", targetLanguage: "fr", text: "こんにちは 世界")
        XCTAssertNil(clearedHit)
    }

    func testTextGrouperLatinParagraphsCJKAndMultiColumnMenus() {
        let topScreenRect = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5)
        let bottomScreenRect = CGRect(x: 0.0, y: 0.5, width: 1.0, height: 0.5)

        let lines: [RBRecognizedLine] = [
            // Wrapped English dialogue on top screen (with soft hyphen)
            RBRecognizedLine(
                text: "The ancient king-",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.10, y: 0.70, width: 0.65, height: 0.08),
                screenIndex: 0,
                screenOutputRect: topScreenRect
            ),
            RBRecognizedLine(
                text: "dom awakens tonight.",
                confidence: 0.94,
                screenNormalizedBox: CGRect(x: 0.10, y: 0.80, width: 0.60, height: 0.08),
                screenIndex: 0,
                screenOutputRect: topScreenRect
            ),
            // Two separate RPG menu columns on bottom screen (must NOT merge horizontally!)
            RBRecognizedLine(
                text: "Attack",
                confidence: 0.96,
                screenNormalizedBox: CGRect(x: 0.08, y: 0.20, width: 0.22, height: 0.08),
                screenIndex: 1,
                screenOutputRect: bottomScreenRect
            ),
            RBRecognizedLine(
                text: "Magic",
                confidence: 0.96,
                screenNormalizedBox: CGRect(x: 0.62, y: 0.20, width: 0.22, height: 0.08),
                screenIndex: 1,
                screenOutputRect: bottomScreenRect
            ),
            // Noise token (single digit) should be filtered out
            RBRecognizedLine(
                text: "99",
                confidence: 0.99,
                screenNormalizedBox: CGRect(x: 0.88, y: 0.05, width: 0.05, height: 0.05),
                screenIndex: 0,
                screenOutputRect: topScreenRect
            ),
        ]

        let blocks = RBTranslationTextGrouper.group(lines: lines)
        XCTAssertEqual(blocks.count, 3)

        let topBlocks = blocks.filter { $0.screenIndex == 0 }
        XCTAssertEqual(topBlocks.count, 1)
        XCTAssertEqual(topBlocks[0].text, "The ancient kingdom awakens tonight.")
        // Top screen maps y in [0, 0.5]
        XCTAssertLessThanOrEqual(topBlocks[0].overlayNormalizedBox.maxY, 0.501)

        let bottomBlocks = blocks.filter { $0.screenIndex == 1 }
        XCTAssertEqual(bottomBlocks.count, 2)
        XCTAssertEqual(Set(bottomBlocks.map(\.text)), Set(["Attack", "Magic"]))
        // Bottom screen maps y in [0.5, 1.0]
        XCTAssertGreaterThanOrEqual(bottomBlocks[0].overlayNormalizedBox.minY, 0.5)

        // CJK joining must not insert spurious ASCII spaces.
        XCTAssertEqual(
            RBTranslationTextGrouper.joinFragments("勇者は剣を", "手に入れた！", sameLine: false),
            "勇者は剣を手に入れた！"
        )
    }

    func testStabilizerAntiFlickerAndJitterSmoothing() {
        var stabilizer = RBTranslationStabilizer(graceMissingPasses: 1)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        let b1 = RBTranslatedTextBlock(
            stableID: "tmp_1",
            sourceText: "Hello adventurer",
            translatedText: "Bonjour aventurier",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.10, y: 0.70, width: 0.50, height: 0.12),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false
        )
        let pass1 = stabilizer.update(with: [b1])
        XCTAssertEqual(pass1.count, 1)
        let assignedID = pass1[0].stableID

        // Tiny OCR jitter (+0.004) keeps the same stable ID and blends smoothly.
        let b2 = RBTranslatedTextBlock(
            stableID: "tmp_2",
            sourceText: "Hello adventurer",
            translatedText: "Bonjour aventurier",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.104, y: 0.702, width: 0.50, height: 0.12),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: true
        )
        let pass2 = stabilizer.update(with: [b2])
        XCTAssertEqual(pass2.count, 1)
        XCTAssertEqual(pass2[0].stableID, assignedID)
        XCTAssertLessThan(abs(pass2[0].overlayNormalizedBox.origin.x - 0.1014), 0.001)

        // Single empty OCR hiccup holds the block for 1 grace pass.
        let pass3 = stabilizer.update(with: [])
        XCTAssertEqual(pass3.count, 1)
        XCTAssertEqual(pass3[0].stableID, assignedID)

        // Second consecutive empty pass clears it cleanly.
        let pass4 = stabilizer.update(with: [])
        XCTAssertTrue(pass4.isEmpty)
    }

    func testChangeDetectorSkipsUnchangedAndDetectsROIChange() {
        var detector = RBTranslationChangeDetector()
        let imgA = renderSyntheticDialogueImage(lines: ["WELCOME HERO"])
        let imgB = renderSyntheticDialogueImage(lines: ["WELCOME HERO"])
        let imgC = renderSyntheticDialogueImage(lines: ["NEW QUEST UNLOCKED", "PRESS START"])

        let sigA = detector.signature(from: imgA)!
        let sigB = detector.signature(from: imgB)!
        let sigC = detector.signature(from: imgC)!

        XCTAssertTrue(detector.evaluateAndCommit(signature: sigA))
        XCTAssertFalse(detector.evaluateAndCommit(signature: sigB))
        XCTAssertTrue(detector.evaluateAndCommit(signature: sigC))
        XCTAssertTrue(detector.evaluateAndCommit(signature: sigC, force: true))
    }

    func testAppleTranslationClientIdentifierOrderingAndRejection() throws {
        let mapped = try RBTranslationAppleEngine.mapResponses(
            [
                (clientIdentifier: "s0_b1", targetText: "Magie"),
                (clientIdentifier: "s0_b0", targetText: "Attaque"),
            ],
            expectedIDs: ["s0_b0", "s0_b1"]
        )
        XCTAssertEqual(mapped["s0_b0"], "Attaque")
        XCTAssertEqual(mapped["s0_b1"], "Magie")

        XCTAssertThrowsError(
            try RBTranslationAppleEngine.mapResponses(
                [(clientIdentifier: "s0_b0", targetText: "Attaque")],
                expectedIDs: ["s0_b0", "s0_b1"]
            )
        )
        XCTAssertThrowsError(
            try RBTranslationAppleEngine.mapResponses(
                [
                    (clientIdentifier: "s0_b0", targetText: "A"),
                    (clientIdentifier: "s0_b0", targetText: "B"),
                ],
                expectedIDs: ["s0_b0", "s0_b1"]
            )
        )
    }

    func testLocaleCoverageAndRTLDetection() {
        for locale in RBTranslationLocale.supportedAppLocales {
            XCTAssertFalse(RBTranslationLocale.string("menu_title", locale: locale).isEmpty, locale)
            XCTAssertFalse(RBTranslationLocale.string("enable_translation", locale: locale).isEmpty, locale)
            XCTAssertFalse(RBTranslationLocale.string("footer_privacy", locale: locale).isEmpty, locale)
        }
        XCTAssertEqual(RBTranslationLocale.string("menu_title", locale: "fr"), "Traduction automatique")
        XCTAssertTrue(RBTranslationLocale.isRightToLeft(language: "ar"))
        XCTAssertTrue(RBTranslationLocale.isRightToLeft(language: "he-IL"))
        XCTAssertFalse(RBTranslationLocale.isRightToLeft(language: "fr"))
        XCTAssertFalse(RBTranslationLocale.isRightToLeft(language: "ja"))
    }

    @MainActor
    func testOverlayNonInteractiveHitTestAndDualScreenClamping() {
        let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let topRect = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.5)
        let block = RBTranslatedTextBlock(
            stableID: "ds_top",
            sourceText: "Top Screen Text",
            translatedText: "Texte écran supérieur",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.05, y: 0.44, width: 0.90, height: 0.08),
            screenIndex: 0,
            screenOutputRect: topRect,
            lineCount: 1,
            fromCache: false
        )

        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        overlay.update(blocks: [block], settings: settings)
        overlay.layoutIfNeeded()

        // Must never intercept touches anywhere on the overlay.
        XCTAssertNil(overlay.hitTest(CGPoint(x: 200, y: 360), with: nil))
        XCTAssertFalse(overlay.point(inside: CGPoint(x: 200, y: 360), with: nil))

        // Top screen bubble must stay strictly clamped inside top screen [0, 400].
        let computed = RBTranslationOverlayView.computeOverlayFrame(
            for: block,
            in: overlay.bounds
        )
        XCTAssertLessThanOrEqual(computed.maxY, 400.0)
        XCTAssertGreaterThanOrEqual(computed.minY, 0.0)
    }

    @MainActor
    func testDisabledSessionHasZeroCaptureAndWantsFrameFalse() {
        let store = RBTranslationSettingsStore(fileURL: makeTempURL("disabled.json"))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let session = RBTranslationSwiftSession(
            engineId: "test",
            gameId: "DISABLED_GAME",
            gameTitle: "Disabled Game",
            locale: "fr",
            overlayContainer: container,
            renderViewProvider: nil,
            screenDescriptorsProvider: nil,
            store: store,
            translator: MockGameTranslator()
        )
        XCTAssertFalse(session.wantsFrameNow())
        XCTAssertTrue(container.subviews.isEmpty)
        session.invalidate()
    }

    func testRealAppleVisionOCREndToEndPipelineAndPrivacySafeMetrics() async throws {
        let secretDialogue = "WELCOME TO THE CASTLE"
        let img = renderSyntheticDialogueImage(lines: [secretDialogue])
        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let logURL = makeTempURL("rewind_translation_live.log")
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: logURL)

        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        metrics.updateMode(enabled: true, continuousMode: true, cadenceMs: 450, offlineReady: true)

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics
        )

        let frame1 = RBTranslationCapturedFrame(cgImage: img, screens: [.fullScreen], forceRefresh: true)
        let result1 = await worker.processSingleFrame(frame1)
        XCTAssertNotNil(result1)
        XCTAssertFalse(result1?.isEmpty ?? true, "Real Apple Vision OCR should recognize rendered text")
        XCTAssertTrue(result1?.first?.translatedText.hasPrefix("[FR] ") ?? false)
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Identical second frame without force must be skipped before OCR.
        let frame2 = RBTranslationCapturedFrame(cgImage: img, screens: [.fullScreen], forceRefresh: false)
        let result2 = await worker.processSingleFrame(frame2)
        XCTAssertNil(result2)
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Forced re-OCR of the same dialogue must hit the translation cache (zero new translator calls!).
        let frame3 = RBTranslationCapturedFrame(cgImage: img, screens: [.fullScreen], forceRefresh: true)
        let result3 = await worker.processSingleFrame(frame3)
        XCTAssertNotNil(result3)
        XCTAssertTrue(result3?.first?.fromCache ?? false)
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Flush LiveDebug metrics journal and verify strict privacy (no dialogue text logged).
        metrics.flushNow(reason: "test_end")
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logged.contains("event=rewind_translation_test_end"))
        XCTAssertTrue(logged.contains("engine=libretro"))
        XCTAssertTrue(logged.contains("cache_hits=1"))
        XCTAssertFalse(logged.contains(secretDialogue))
        XCTAssertFalse(logged.contains("[FR]"))
    }

    func testMetalCaptureDimensionsAndTopLeftOrientation() async {
        let dims = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 1920,
            sourceHeight: 1080,
            maxDimension: 960
        )
        XCTAssertEqual(dims.width, 960)
        XCTAssertEqual(dims.height, 540)

        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 64,
            height: 64,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else { return }

        // Top half white (255), bottom half black (0) in Metal top-left origin.
        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        for y in 0..<32 {
            for x in 0..<64 {
                let offset = (y * 64 + x) * 4
                pixels[offset] = 255
                pixels[offset + 1] = 255
                pixels[offset + 2] = 255
                pixels[offset + 3] = 255
            }
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, 64, 64),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: 64 * 4
        )

        let capture = RBTranslationMetalCapture(maxDimension: 256)
        let sampled: (top: UInt8, bottom: UInt8) = await withCheckedContinuation { continuation in
            capture.captureAsync(
                texture: texture,
                screens: [.fullScreen],
                verticallyFlipped: false,
                forceRefresh: true
            ) { frame in
                var topLuma: UInt8 = 0
                var bottomLuma: UInt8 = 255
                if case let .pixelBuffer(pb) = frame.payload {
                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                    if let base = CVPixelBufferGetBaseAddress(pb) {
                        let bpr = CVPixelBufferGetBytesPerRow(pb)
                        let height = CVPixelBufferGetHeight(pb)
                        let ptr = base.assumingMemoryBound(to: UInt8.self)
                        topLuma = ptr[4 * bpr + 4 * 4]
                        bottomLuma = ptr[(height - 5) * bpr + 4 * 4]
                    }
                }
                continuation.resume(returning: (topLuma, bottomLuma))
            }
        }

        XCTAssertGreaterThan(sampled.top, 200, "Top rows must stay at top (no Y-flip)")
        XCTAssertLessThan(sampled.bottom, 50, "Bottom rows must stay at bottom (no Y-flip)")
        capture.releaseResources()
    }

    func testMetalCaptureRetroUpscaleZeroAlphaXRGB8888AndVerticallyFlipped() async {
        // 1. Retro 256x224 SNES frame must upscale 3x to 768x672 so 8px fonts reach Vision's sweet spot.
        let retroDims = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 256,
            sourceHeight: 224,
            minDimension: 768,
            maxDimension: 1024
        )
        XCTAssertEqual(retroDims.width, 768)
        XCTAssertEqual(retroDims.height, 672)

        // 2. Active crop extracts top-left 256x224 from a 512x448 upload texture cleanly.
        let halfRegion = RBTranslationScreenRegion(
            screenIndex: 0,
            sourceRect: CGRect(x: 0, y: 0, width: 0.5, height: 0.5),
            outputRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            rotationSteps: 0
        )
        let cropped = RBTranslationMetalCapture.computeActiveCrop(for: [halfRegion])
        XCTAssertEqual(cropped.crop, CGRect(x: 0, y: 0, width: 0.5, height: 0.5))
        XCTAssertEqual(cropped.remappedScreens.first?.sourceRect, CGRect(x: 0, y: 0, width: 1, height: 1))

        guard let device = MTLCreateSystemDefaultDevice() else { return }

        // 3. Zero-alpha BGRA8Unorm (Libretro RETRO_PIXEL_FORMAT_XRGB8888) + verticallyFlipped=true
        //    must output opaque alpha=255 and flip bottom-bright to top-bright.
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 64,
            height: 64,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let xrgbTexture = device.makeTexture(descriptor: desc) else { return }

        var pixels = [UInt8](repeating: 0, count: 64 * 64 * 4)
        // Bottom half bright white with alpha = 0 (XRGB8888 + OpenGL flipped).
        for y in 32..<64 {
            for x in 0..<64 {
                let offset = (y * 64 + x) * 4
                pixels[offset] = 255     // B
                pixels[offset + 1] = 255 // G
                pixels[offset + 2] = 255 // R
                pixels[offset + 3] = 0   // A = 0!
            }
        }
        xrgbTexture.replace(
            region: MTLRegionMake2D(0, 0, 64, 64),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: 64 * 4
        )

        let capture = RBTranslationMetalCapture(minDimension: 256, maxDimension: 512)
        let result: (topLuma: UInt8, topAlpha: UInt8, bottomLuma: UInt8, flippedOut: Bool) =
            await withCheckedContinuation { continuation in
                capture.captureAsync(
                    texture: xrgbTexture,
                    screens: [.fullScreen],
                    verticallyFlipped: true,
                    forceRefresh: true
                ) { frame in
                    var topLuma: UInt8 = 0
                    var topAlpha: UInt8 = 0
                    var bottomLuma: UInt8 = 255
                    if case let .pixelBuffer(pb) = frame.payload {
                        CVPixelBufferLockBaseAddress(pb, .readOnly)
                        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                        if let base = CVPixelBufferGetBaseAddress(pb) {
                            let bpr = CVPixelBufferGetBytesPerRow(pb)
                            let h = CVPixelBufferGetHeight(pb)
                            let ptr = base.assumingMemoryBound(to: UInt8.self)
                            topLuma = ptr[4 * bpr + 4 * 4]
                            topAlpha = ptr[4 * bpr + 4 * 4 + 3]
                            bottomLuma = ptr[(h - 5) * bpr + 4 * 4]
                        }
                    }
                    continuation.resume(returning: (topLuma, topAlpha, bottomLuma, frame.verticallyFlipped))
                }
            }

        XCTAssertEqual(result.topAlpha, 255, "Shader must force opaque alpha=255 for XRGB8888 textures")
        XCTAssertGreaterThan(result.topLuma, 200, "Flipped GL texture must be upright in output buffer")
        XCTAssertLessThan(result.bottomLuma, 50)
        XCTAssertFalse(result.flippedOut, "Captured buffer must report verticallyFlipped=false after shader flip")

        // 4. Low-resolution 256x224 retro dialogue texture upscaled via Metal shader -> Apple Vision OCR.
        let retroSize = CGSize(width: 256, height: 224)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let retroImg = UIGraphicsImageRenderer(size: retroSize, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: retroSize))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("Please create a name" as NSString).draw(at: CGPoint(x: 20, y: 150), withAttributes: attrs)
            ("for yourself." as NSString).draw(at: CGPoint(x: 20, y: 168), withAttributes: attrs)
        }
        if let cg = retroImg.cgImage {
            var bgra = [UInt8](repeating: 0, count: 256 * 224 * 4)
            let cs = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            if let ctx = CGContext(
                data: &bgra,
                width: 256,
                height: 224,
                bitsPerComponent: 8,
                bytesPerRow: 256 * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            ) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 256, height: 224))
                // Zero out alpha bytes to simulate RETRO_PIXEL_FORMAT_XRGB8888.
                for i in stride(from: 3, to: bgra.count, by: 4) { bgra[i] = 0 }
                let retroDesc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: 256,
                    height: 224,
                    mipmapped: false
                )
                retroDesc.usage = [.shaderRead]
                if let retroTex = device.makeTexture(descriptor: retroDesc) {
                    retroTex.replace(
                        region: MTLRegionMake2D(0, 0, 256, 224),
                        mipmapLevel: 0,
                        withBytes: bgra,
                        bytesPerRow: 256 * 4
                    )
                    let upscaleCapture = RBTranslationMetalCapture(minDimension: 768, maxDimension: 1024)
                    let capturedFrame: RBTranslationCapturedFrame = await withCheckedContinuation { cont in
                        upscaleCapture.captureAsync(
                            texture: retroTex,
                            screens: [.fullScreen],
                            verticallyFlipped: false,
                            forceRefresh: true
                        ) { cont.resume(returning: $0) }
                    }
                    if case let .pixelBuffer(pb) = capturedFrame.payload {
                        XCTAssertEqual(CVPixelBufferGetWidth(pb), 768)
                        XCTAssertEqual(CVPixelBufferGetHeight(pb), 672)
                        let ocr = RBTranslationVisionEngine().recognize(
                            pixelBuffer: pb,
                            screens: capturedFrame.screens,
                            preferredSourceLanguage: "auto",
                            useFastRecognition: false,
                            verticallyFlipped: false,
                            targetLanguage: "fr",
                            installedSourceLanguages: ["en"]
                        )
                        let joined = ocr.lines.map(\.text).joined(separator: " ").lowercased()
                        XCTAssertTrue(joined.contains("create") || joined.contains("name"), "Retro 256x224 OCR got: \(joined)")
                        XCTAssertEqual(ocr.detectedLanguage, "en")
                    }
                    upscaleCapture.releaseResources()
                }
            }
        }
        capture.releaseResources()
    }

    func testHUDNoiseFilteringAndInstalledLanguagePreferenceAndSceneCut() {
        // Single hallucinated CJK glyph glued to HUD score digits must be rejected.
        XCTAssertFalse(RBTranslationTextGrouper.isMeaningfulGameText("泰98869888"))
        XCTAssertFalse(RBTranslationTextGrouper.isMeaningfulGameText("导98869888"))
        XCTAssertFalse(RBTranslationTextGrouper.isMeaningfulGameText("SP 020/020"))
        XCTAssertTrue(RBTranslationTextGrouper.isMeaningfulGameText("剣"))
        XCTAssertTrue(RBTranslationTextGrouper.isMeaningfulGameText("Please create a name for yourself."))

        // Identical untranslated proper nouns must be filtered out from overlay bubbles.
        XCTAssertTrue(RBTranslationTextGrouper.isEffectivelyUntranslated(source: "FILLMORE", translated: "Fillmore"))
        XCTAssertFalse(RBTranslationTextGrouper.isEffectivelyUntranslated(source: "Press B Button", translated: "Appuyez sur B"))

        // Auto-detection must favor installed "en" over noisy Indonesian/German guesses on retro pixel text.
        let noisyLines = [
            RBRecognizedLine(
                text: "泰98869888",
                confidence: 0.6,
                screenNormalizedBox: CGRect(x: 0.7, y: 0.02, width: 0.2, height: 0.05),
                screenIndex: 0,
                screenOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1)
            ),
            RBRecognizedLine(
                text: "Pleassurseite a name",
                confidence: 0.7,
                screenNormalizedBox: CGRect(x: 0.1, y: 0.75, width: 0.6, height: 0.08),
                screenIndex: 0,
                screenOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1)
            ),
        ]
        let detected = RBTranslationVisionEngine.detectDominantLanguage(
            from: noisyLines,
            preferredSourceLanguage: "auto",
            targetLanguage: "fr",
            installedSourceLanguages: ["en"]
        )
        XCTAssertEqual(detected, "en")

        // Uniform dark frame and large luma transitions must signal scene cut so stale subtitles clear immediately.
        var detector = RBTranslationChangeDetector()
        let brightSig = RBTranslationChangeDetector.Signature(
            grid: [UInt8](repeating: 200, count: 256),
            gridWidth: 16,
            gridHeight: 16
        )
        let darkSig = RBTranslationChangeDetector.Signature(
            grid: [UInt8](repeating: 4, count: 256),
            gridWidth: 16,
            gridHeight: 16
        )
        _ = detector.evaluateDetailedAndCommit(signature: brightSig)
        let darkEval = detector.evaluateDetailedAndCommit(signature: darkSig)
        XCTAssertTrue(darkEval.isUniformDark)
        XCTAssertTrue(darkEval.majorSceneCut)
    }

    @MainActor
    func testImmediateTranslateCallsCloseAndResumeAndUnpausesSession() async {
        let store = RBTranslationSettingsStore(fileURL: makeTempURL("manual_resume.json"))
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let session = RBTranslationSwiftSession(
            engineId: "libretro",
            gameId: "ACTRAISER",
            gameTitle: "ActRaiser",
            locale: "fr",
            overlayContainer: container,
            renderViewProvider: nil,
            screenDescriptorsProvider: nil,
            store: store,
            translator: MockGameTranslator()
        )
        session.setPaused(true)
        try? await Task.sleep(for: .milliseconds(50))

        var closeAndResumeCalled = false
        guard let menuVC = session.makeSettingsViewController(
            onDismiss: nil,
            onCloseAndResume: {
                closeAndResumeCalled = true
                session.setPaused(false)
            }
        ) as? RBTranslationMenuViewController else {
            XCTFail("Expected RBTranslationMenuViewController")
            return
        }

        menuVC.triggerImmediateTranslationAndClose()
        XCTAssertTrue(closeAndResumeCalled, "Tapping Translate Now must invoke engine onCloseAndResume")

        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(session.wantsFrameNow(), "Session must be unpaused and armed for immediate capture")
        session.invalidate()
    }

    func testVirtualKeyboardAndNameEntrySlotAreNotTranslated() {
        // Real ActRaiser SNES OCR patterns + QWERTY/AZERTY + Japanese Hiragana/Katakana grids must be rejected.
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("A B C D E F G H I J K L M"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("N O P Q R S T U V W X Y Z"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("a b c d e f g h i j k l m"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("n o p q r s t u v w x y z"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("0 1 2 3 4 5 6 7 8 9 . BS ED"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("0 / 23456789. B Eo"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("•ABCDEF GH IJKL NOPQRSTUVWXY abcdefghijkl m r Stuv•xyZ 4 5 6 7 8 9. B ; Ep"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("ABCDEFGHIJKL PAS DE PORS TUVWXY abcdefg hijkl m nop"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("Q W E R T Y U I O P"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("A Z E R T Y U I O P"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("あ い う え お か き く け こ"))
        XCTAssertTrue(RBTranslationTextGrouper.isVirtualKeyboardText("ア イ ウ エ オ カ キ ク ケ コ"))

        // Real game dialogue and menus must NEVER be mistaken for a virtual keyboard.
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("Please enter Master's name."))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("Press B Button to enter any letter you select."))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("I am the Angel sent to help you recover your lost strength."))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("ありがとうございました"))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("Attack"))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("Almost"))
        XCTAssertFalse(RBTranslationTextGrouper.isVirtualKeyboardText("1. New Game"))

        // Full character-naming screen: keep the prompt, drop BOTH the keyboard grid and the typed player name ("CorE").
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let namingScreenLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "Please enter Master's name.",
                confidence: 0.92,
                screenNormalizedBox: CGRect(x: 0.14, y: 0.18, width: 0.70, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "CorE",
                confidence: 0.85,
                screenNormalizedBox: CGRect(x: 0.40, y: 0.30, width: 0.16, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "A B C D E F G H I J K L M",
                confidence: 0.90,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.48, width: 0.68, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "N O P Q R S T U V W X Y Z",
                confidence: 0.90,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.56, width: 0.68, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "0 1 2 3 4 5 6 7 8 9 . BS ED",
                confidence: 0.88,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.80, width: 0.68, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]
        let grouped = RBTranslationTextGrouper.group(lines: namingScreenLines)
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped.first?.text, "Please enter Master's name.")
    }

    func testGrouperPreventsLineInterleavingAndSuppressesCornerHUDAndSpriteNoise() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // Mixed-height uppercase/lowercase dialogue lines (as observed in ActRaiser) must merge in
        // strict reading order into ONE single non-overlapping block (never L1+L3 interleaved with L2+L4).
        let mixedCaseLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "Press Y Button",
                confidence: 0.88,
                screenNormalizedBox: CGRect(x: 0.18, y: 0.68, width: 0.45, height: 0.055),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "to cancel any letter",
                confidence: 0.86,
                screenNormalizedBox: CGRect(x: 0.18, y: 0.74, width: 0.55, height: 0.028),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "entry. Press START Button",
                confidence: 0.88,
                screenNormalizedBox: CGRect(x: 0.18, y: 0.79, width: 0.62, height: 0.055),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "once you have created your name.",
                confidence: 0.85,
                screenNormalizedBox: CGRect(x: 0.18, y: 0.85, width: 0.66, height: 0.028),
                screenIndex: 0,
                screenOutputRect: full
            ),
            // Noisy top-left HUD bar (gem icon + town + health pips) must be suppressed.
            RBRecognizedLine(
                text: "[SIMOFILLMORE ANGE TITI",
                confidence: 0.52,
                screenNormalizedBox: CGRect(x: 0.04, y: 0.02, width: 0.34, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "CSIMJFILLMORE ANGEL III",
                confidence: 0.70,
                screenNormalizedBox: CGRect(x: 0.04, y: 0.02, width: 0.36, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            // Low-confidence sprite hallucination in the middle of the clouds must be suppressed.
            RBRecognizedLine(
                text: "Demi-cadrati",
                confidence: 0.39,
                screenNormalizedBox: CGRect(x: 0.47, y: 0.45, width: 0.08, height: 0.04),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]

        let blocks = RBTranslationTextGrouper.group(lines: mixedCaseLines)
        XCTAssertEqual(blocks.count, 1, "Expected 1 unified dialogue block without HUD/sprite noise, got: \(blocks.map(\.text))")
        XCTAssertEqual(
            blocks[0].text,
            "Press Y Button to cancel any letter entry. Press START Button once you have created your name."
        )

        // OCR gibberish vs legitimate game codes.
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("ANGEL ||||||||"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("[SIMOFILLMORE"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("Fer:ro\" wil1"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("L'oe00le"))
        XCTAssertFalse(RBTranslationTextGrouper.isLikelyOCRGibberish("TIP:Hold B to run"))
        XCTAssertFalse(RBTranslationTextGrouper.isLikelyOCRGibberish("Play PS2 and 3DS games"))
    }

    func testStabilizerPreventsStackedGhostBoxesAndResistsSingleCharOCRFlicker() {
        var stabilizer = RBTranslationStabilizer(graceMissingPasses: 1)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // Pass 1: clean 4-line dialogue block.
        let cleanDialogue = RBTranslatedTextBlock(
            stableID: "b0",
            sourceText: "This all came about because of a demon they call Tanzra, the one who sealed your power.",
            translatedText: "Tout cela est arrivé à cause d'un démon qu'ils appellent Tanzra, celui qui a scellé votre pouvoir.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.68, width: 0.68, height: 0.24),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4,
            fromCache: false,
            confidence: 0.88
        )
        let p1 = stabilizer.update(with: [cleanDialogue])
        XCTAssertEqual(p1.count, 1)
        let stableID = p1[0].stableID

        // Pass 2: noisy OCR pass on the same box ("ca 11" instead of "call") must NOT degrade/flicker the clean translation!
        let noisyGlitch = RBTranslatedTextBlock(
            stableID: "b0",
            sourceText: "This all came about because of a demon they ca 11 Tanzra, the one who sealed your power.",
            translatedText: "Tout cela est arrivé à cause d'un démon qu'ils ca 11 Tanzra, celui qui a scellé votre pouvoir.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.165, y: 0.682, width: 0.675, height: 0.238),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4,
            fromCache: false,
            confidence: 0.72
        )
        let p2 = stabilizer.update(with: [noisyGlitch])
        XCTAssertEqual(p2.count, 1)
        XCTAssertEqual(p2[0].stableID, stableID)
        XCTAssertEqual(p2[0].translatedText, cleanDialogue.translatedText)

        // Pass 3: dialogue splits into two smaller sub-blocks inside the old box — old 4-line ghost MUST NOT stack!
        let topHalf = RBTranslatedTextBlock(
            stableID: "s0",
            sourceText: "New dialogue top line",
            translatedText: "Nouveau dialogue haut",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.68, width: 0.68, height: 0.08),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.90
        )
        let bottomHalf = RBTranslatedTextBlock(
            stableID: "s1",
            sourceText: "New dialogue bottom line",
            translatedText: "Nouveau dialogue bas",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.80, width: 0.68, height: 0.08),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.90
        )
        let p3 = stabilizer.update(with: [topHalf, bottomHalf])
        XCTAssertEqual(p3.count, 2)
        // Verify strict non-overlap invariant across all emitted blocks.
        XCTAssertLessThan(
            RBTranslationStabilizer.overlapRatio(p3[0].overlayNormalizedBox, p3[1].overlayNormalizedBox),
            0.25
        )
    }

    func testPipelineLocksStaticDialogueOverMovingBackgroundAndSettlesScrollingText() async {
        // Render a game screen with an animated top sky (changing clouds) and a STATIC bottom dialogue box.
        func renderScene(skyOffset: CGFloat, dialogueLines: [String]) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
                // Animated sky in upper 55% of frame.
                UIColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 200))
                UIColor.white.setFill()
                for i in 0..<4 {
                    let x = (CGFloat(i) * 180.0 + skyOffset).truncatingRemainder(dividingBy: size.width)
                    ctx.fill(CGRect(x: x, y: 40 + CGFloat(i % 2) * 55, width: 95, height: 42))
                }
                // Static black dialogue box in bottom 38% of frame.
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 36, y: 225, width: 568, height: 120))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                var y: CGFloat = 242
                for line in dialogueLines {
                    (line as NSString).draw(at: CGPoint(x: 56, y: y), withAttributes: attrs)
                    y += 38
                }
            }.cgImage!
        }

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("lock.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 2.0,
            maxMotionWaitSeconds: 0.85
        )

        // Frame 1 (t=10.0): initial dialogue recognized, translated, and ROI-locked.
        let img1 = renderScene(skyOffset: 0, dialogueLines: ["HERO AWAKENS NOW", "SAVE THE KINGDOM"])
        let res1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img1, screens: [.fullScreen], capturedAtUptime: 10.0, forceRefresh: false)
        )
        XCTAssertNotNil(res1)
        XCTAssertEqual(res1?.count, 1)
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Frame 2 (t=10.45): sky clouds moved dramatically, dialogue box is 100% static -> MUST SKIP OCR completely!
        let img2 = renderScene(skyOffset: 90, dialogueLines: ["HERO AWAKENS NOW", "SAVE THE KINGDOM"])
        let res2 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img2, screens: [.fullScreen], capturedAtUptime: 10.45, forceRefresh: false)
        )
        XCTAssertNil(res2, "Moving sky outside static dialogue box must NOT re-trigger OCR or rewrite box")
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Frame 3 (t=12.50): outside rescan interval elapsed — locked dialogue MUST remain frozen with zero re-translation!
        let img3 = renderScene(skyOffset: 170, dialogueLines: ["HERO AWAKENS NOW", "SAVE THE KINGDOM"])
        let res3 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img3, screens: [.fullScreen], capturedAtUptime: 12.50, forceRefresh: false)
        )
        XCTAssertEqual(res3?.first?.stableID, res1?.first?.stableID)
        XCTAssertEqual(res3?.first?.translatedText, res1?.first?.translatedText)
        XCTAssertEqual(mockTranslator.batchCalls, 1, "Locked dialogue box must never be re-translated")

        // Frame 4 (t=13.00): dialogue starts scrolling/typing (mid-scroll partial text) -> enters settle debounce (NO OCR!).
        let img4 = renderScene(skyOffset: 210, dialogueLines: ["THE DARK LORD"])
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img4, screens: [.fullScreen], capturedAtUptime: 13.00, forceRefresh: false)
        )
        XCTAssertEqual(mockTranslator.batchCalls, 1, "Mid-scroll frame must defer translation until text settles")

        // Frame 5 (t=13.20): still typing/changing -> STILL deferred!
        let img5 = renderScene(skyOffset: 230, dialogueLines: ["THE DARK LORD", "HAS RETURNED"])
        let res5 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img5, screens: [.fullScreen], capturedAtUptime: 13.20, forceRefresh: false)
        )
        XCTAssertNil(res5, "Active typewriter frame must wait until settled")
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Frame 6 (t=13.40): text pixels identical to Frame 5 (SETTLED!) -> translates ONCE cleanly!
        let img6 = renderScene(skyOffset: 250, dialogueLines: ["THE DARK LORD", "HAS RETURNED"])
        let res6 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img6, screens: [.fullScreen], capturedAtUptime: 13.40, forceRefresh: false)
        )
        XCTAssertNotNil(res6)
        XCTAssertEqual(res6?.count, 1)
        XCTAssertEqual(mockTranslator.batchCalls, 2, "Settled dialogue must translate cleanly in a single pass")
    }

    @MainActor
    func testOverlayHideAllDoesNotWipeFreshlyAddedBubbles() async {
        let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true

        let blockA = RBTranslatedTextBlock(
            stableID: "a",
            sourceText: "First",
            translatedText: "Premier",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.1),
            screenIndex: 0,
            screenOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            lineCount: 1,
            fromCache: false
        )
        let blockB = RBTranslatedTextBlock(
            stableID: "b",
            sourceText: "Second",
            translatedText: "Deuxième",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.1, y: 0.7, width: 0.8, height: 0.1),
            screenIndex: 0,
            screenOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            lineCount: 1,
            fromCache: false
        )

        overlay.update(blocks: [blockA], settings: settings)
        // Trigger hideAll (empty) immediately followed by a fresh block before fade-out finishes.
        overlay.update(blocks: [], settings: settings)
        overlay.update(blocks: [blockB], settings: settings)

        try? await Task.sleep(for: .milliseconds(220))

        // Fresh bubble B must still be attached (subtitleContainer + statusBanner + bubble B = 3 subviews).
        XCTAssertGreaterThanOrEqual(overlay.subviews.count, 3)
    }
}
