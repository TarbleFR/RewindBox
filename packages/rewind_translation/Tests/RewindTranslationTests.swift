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

/// Translator double that maps menu/dialogue phrases realistically AND strips any newline
/// inside a single request (mirroring real Apple Translation behavior).
private final class RealisticFlatteningTranslator: RBTextTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    private let dictionary: [String: String] = [
        "Beginner": "Débutant",
        "Normal": "Normal",
        "Expert": "Expert",
        "Level": "Niveau",
        "Easy": "Facile",
        "Hard": "Difficile",
        "New Game": "Nouvelle partie",
        "Continue": "Continuer",
        "Options": "Paramètres",
        "Are you awake?": "Êtes-vous réveillé ?",
        "I am the Angel sent to help you.": "Je suis l'Ange envoyé pour vous aider.",
    ]

    var calls: Int { lock.withLock { _calls } }

    func translateBatch(
        _ items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        lock.withLock { _calls += 1 }
        var out: [String: String] = [:]
        for item in items {
            let flat = item.text.replacingOccurrences(of: "\n", with: " ")
            out[item.id] = dictionary[flat] ?? ("[FR] " + flat)
        }
        return out
    }

    func checkAvailability(sourceLanguage: String?, targetLanguage: String) async -> RBTranslationAvailabilityState { .installed }
    func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {}
    func supportedLanguageCodes() async -> [String] { ["en", "fr"] }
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
        XCTAssertEqual(
            res6?.count,
            1,
            "Settled dialogue must merge into 1 block, got: \(res6?.map(\.sourceText) ?? [])"
        )
        XCTAssertTrue(
            res6?.first?.sourceText.localizedCaseInsensitiveContains("LORD") == true
                && res6?.first?.sourceText.localizedCaseInsensitiveContains("RETURNED") == true,
            "All words of settled dialogue must be preserved without false watermark dropping, got: \(res6?.first?.sourceText ?? "nil")"
        )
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

    func testMenuItemsStaySeparatedAndPreserveOrderMarkersAndAlignment() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Difficulty selector ("Beginner" / "▶ Normal" / "Expert") MUST remain 3 distinct blocks
        //    in exact vertical order with center alignment and preserved cursor prefix — never collapsed
        //    into "Beginner Normal Expert" / "Expert normal débutant".
        let difficultyLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "Beginner",
                confidence: 0.94,
                screenNormalizedBox: CGRect(x: 0.40, y: 0.54, width: 0.20, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "▶ Normal",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.38, y: 0.61, width: 0.22, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "Expert",
                confidence: 0.94,
                screenNormalizedBox: CGRect(x: 0.42, y: 0.68, width: 0.16, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]
        let diffBlocks = RBTranslationTextGrouper.group(lines: difficultyLines)
        XCTAssertEqual(diffBlocks.count, 3, "Difficulty options must stay on 3 separate lines, got: \(diffBlocks.map(\.text))")
        XCTAssertEqual(diffBlocks.map(\.text), ["Beginner", "▶ Normal", "Expert"])
        XCTAssertEqual(diffBlocks[1].segments.first?.leadingMarker, "▶ ")
        XCTAssertEqual(diffBlocks[1].segments.first?.text, "Normal")
        XCTAssertEqual(diffBlocks[0].textAlignment, .center)
        XCTAssertEqual(diffBlocks[2].textAlignment, .center)
        XCTAssertLessThan(diffBlocks[0].overlayNormalizedBox.maxY, diffBlocks[1].overlayNormalizedBox.minY)
        XCTAssertLessThan(diffBlocks[1].overlayNormalizedBox.maxY, diffBlocks[2].overlayNormalizedBox.minY)

        // 2. Title screen ("▶ Story mode" / "Action mode" + 3 centered ALL-CAPS copyright rows + "TM")
        //    must drop "TM", keep menu items separate from each other and from the copyright lines.
        let titleLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "TM",
                confidence: 0.90,
                screenNormalizedBox: CGRect(x: 0.80, y: 0.28, width: 0.05, height: 0.03),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "▶ Story mode",
                confidence: 0.93,
                screenNormalizedBox: CGRect(x: 0.33, y: 0.56, width: 0.32, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "Action mode",
                confidence: 0.91,
                screenNormalizedBox: CGRect(x: 0.36, y: 0.66, width: 0.28, height: 0.05),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "ALL RIGHTS RESERVED",
                confidence: 0.92,
                screenNormalizedBox: CGRect(x: 0.23, y: 0.75, width: 0.54, height: 0.045),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "COPYRIGHT 1990 ENIX/QUINTET",
                confidence: 0.92,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.81, width: 0.68, height: 0.045),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "LICENSED BY NINTENDO",
                confidence: 0.92,
                screenNormalizedBox: CGRect(x: 0.24, y: 0.87, width: 0.52, height: 0.045),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]
        let titleBlocks = RBTranslationTextGrouper.group(lines: titleLines)
        XCTAssertFalse(titleBlocks.contains { $0.text == "TM" }, "Trademark superscript must be ignored")
        XCTAssertEqual(titleBlocks.map(\.text), ["▶ Story mode", "Action mode"], "Bottom legal/copyright footers must be suppressed cleanly, got: \(titleBlocks.map(\.text))")

        // Non-copyright centered ALL-CAPS stacked menu banners still remain separate.
        let capsCenterLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "ARCADE MODE", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.30, y: 0.42, width: 0.40, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "TIME ATTACK", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.32, y: 0.48, width: 0.36, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "HIGH SCORES", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.28, y: 0.54, width: 0.44, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        let capsCenterBlocks = RBTranslationTextGrouper.group(lines: capsCenterLines)
        XCTAssertEqual(capsCenterBlocks.map(\.text), ["ARCADE MODE", "TIME ATTACK", "HIGH SCORES"])

        // 3. CJK vertical menus ("初級" / "中級" / "上級") must stay separate while wrapped CJK prose merges.
        let cjkMenuLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "初級",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.42, y: 0.40, width: 0.16, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "中級",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.42, y: 0.49, width: 0.16, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "上級",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.42, y: 0.58, width: 0.16, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]
        let cjkMenuBlocks = RBTranslationTextGrouper.group(lines: cjkMenuLines)
        XCTAssertEqual(cjkMenuBlocks.map(\.text), ["初級", "中級", "上級"])

        let cjkProseLines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "勇者は剣を",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.15, y: 0.72, width: 0.45, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
            RBRecognizedLine(
                text: "手に入れた！",
                confidence: 0.95,
                screenNormalizedBox: CGRect(x: 0.15, y: 0.80, width: 0.45, height: 0.06),
                screenIndex: 0,
                screenOutputRect: full
            ),
        ]
        let cjkProseBlocks = RBTranslationTextGrouper.group(lines: cjkProseLines)
        XCTAssertEqual(cjkProseBlocks.count, 1)
        XCTAssertEqual(cjkProseBlocks[0].text, "勇者は剣を手に入れた！")
    }

    func testTabularStatsAndMultiParagraphDialoguePreserveStructure() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. RPG status sheet must NEVER collapse rows into one blob ("LV 01 SP 020 Next Total Magic").
        let statusLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "LV 01", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.32, y: 0.28, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "HP 08", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.54, y: 0.28, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "SP 020", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.32, y: 0.35, width: 0.16, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "MP 00", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.54, y: 0.35, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Next", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.32, y: 0.43, width: 0.13, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "0080", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.55, y: 0.43, width: 0.13, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Total", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.32, y: 0.50, width: 0.15, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "0000", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.55, y: 0.50, width: 0.13, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Magic", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.32, y: 0.62, width: 0.15, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Item", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.32, y: 0.70, width: 0.12, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        let statusBlocks = RBTranslationTextGrouper.group(lines: statusLines)
        XCTAssertTrue(statusBlocks.contains { $0.text == "Next" })
        XCTAssertTrue(statusBlocks.contains { $0.text == "Total" })
        XCTAssertTrue(statusBlocks.contains { $0.text == "Magic" })
        XCTAssertTrue(statusBlocks.contains { $0.text == "Item" })
        XCTAssertFalse(statusBlocks.contains { $0.text.contains("Next") && $0.text.contains("Total") })

        // 2. Multi-paragraph dialogue with wide-spaced lowercase split ("You must" + "be above")
        //    must rejoin the same row AND preserve explicit paragraph breaks (`\n`) between speaker,
        //    sentence 1, "Patience.", and sentence 2.
        let dialogueLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Sir COO", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.18, y: 0.65, width: 0.20, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "You must", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.18, y: 0.70, width: 0.24, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "be above", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.455, y: 0.712, width: 0.22, height: 0.030), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "level 10.", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.75, width: 0.23, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Patience.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.18, y: 0.80, width: 0.23, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "The time is not yet", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.18, y: 0.85, width: 0.56, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "right.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.18, y: 0.90, width: 0.16, height: 0.042), screenIndex: 0, screenOutputRect: full),
        ]
        let dialogueBlocks = RBTranslationTextGrouper.group(lines: dialogueLines)
        XCTAssertEqual(dialogueBlocks.count, 1, "Multi-paragraph dialogue box should stay one structured block, got: \(dialogueBlocks.map(\.text))")
        XCTAssertEqual(
            dialogueBlocks[0].segments.map(\.text),
            [
                "Sir COO",
                "You must be above level 10.",
                "Patience.",
                "The time is not yet right.",
            ]
        )
        XCTAssertEqual(
            dialogueBlocks[0].text,
            "Sir COO\nYou must be above level 10.\nPatience.\nThe time is not yet right."
        )
    }

    func testPipelinePreservesMenuSeparationAndNewlinesEvenWhenTranslatorFlattensOutput() async {
        // 1. Render a vertical menu with 3 centered choices ("New Game" / "Continue" / "Options").
        let size = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let menuImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let font = UIFont.systemFont(ofSize: 30, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let items = ["New Game", "Continue", "Options"]
            var y: CGFloat = 100
            for text in items {
                let w = (text as NSString).size(withAttributes: attrs).width
                (text as NSString).draw(at: CGPoint(x: (size.width - w) * 0.5, y: y), withAttributes: attrs)
                y += 56
            }
        }.cgImage!

        let translator = RealisticFlatteningTranslator()
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("menu_struct.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: translator,
            cache: cache,
            metrics: metrics
        )
        let result = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: menuImg, screens: [.fullScreen], forceRefresh: true)
        )
        XCTAssertNotNil(result)
        let ordered = (result ?? []).sorted { $0.overlayNormalizedBox.minY < $1.overlayNormalizedBox.minY }
        XCTAssertEqual(ordered.count, 3, "3 stacked menu entries must produce 3 separate translated blocks, got: \(ordered.map(\.translatedText))")
        XCTAssertEqual(ordered.map(\.translatedText), ["Nouvelle partie", "Continuer", "Paramètres"])
        XCTAssertEqual(translator.calls, 1, "All 3 menu items must be translated in a single batched Apple Translation call")

        // 2. Render a 2-paragraph dialogue box ("Are you awake?" + "I am the Angel sent to" / "help you.")
        //    and verify the newline between the two paragraphs is preserved even though the translator
        //    strips any newline inside a single translation request.
        let dialogueImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let font = UIFont.systemFont(ofSize: 28, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
            let lines = [
                "Are you awake?",
                "I am the Angel sent to",
                "help you.",
            ]
            var y: CGFloat = 140
            for text in lines {
                (text as NSString).draw(at: CGPoint(x: 48, y: y), withAttributes: attrs)
                y += 40
            }
        }.cgImage!

        let dialogueResult = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: dialogueImg, screens: [.fullScreen], forceRefresh: true)
        )
        XCTAssertEqual(dialogueResult?.count, 1)
        XCTAssertEqual(
            dialogueResult?.first?.translatedText,
            "Êtes-vous réveillé ?\nJe suis l'Ange envoyé pour vous aider."
        )
        XCTAssertEqual(translator.calls, 2, "Both paragraphs must translate together in one single batch call")
    }

    @MainActor
    func testOverlayFramesPreventStackedMenuOverlapAndRespectAlignment() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let container = CGRect(x: 0, y: 0, width: 844, height: 390)
        // Tightly stacked vertical difficulty options where naive padding would overlap.
        let blocks: [RBTranslatedTextBlock] = [
            RBTranslatedTextBlock(
                stableID: "m0",
                sourceText: "Beginner",
                translatedText: "Débutant",
                targetLanguage: "fr",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.055),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false,
                textAlignment: .center
            ),
            RBTranslatedTextBlock(
                stableID: "m1",
                sourceText: "Normal",
                translatedText: "Normal",
                targetLanguage: "fr",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.40, y: 0.57, width: 0.20, height: 0.055),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false,
                textAlignment: .center
            ),
            RBTranslatedTextBlock(
                stableID: "m2",
                sourceText: "Expert",
                translatedText: "Experto",
                targetLanguage: "es",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.40, y: 0.64, width: 0.20, height: 0.055),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false,
                textAlignment: .center
            ),
        ]

        let frames = RBTranslationOverlayView.computeOverlayFrames(for: blocks, in: container)
        XCTAssertEqual(frames.count, 3)
        XCTAssertLessThan(frames[0].maxY, frames[1].minY, "Stacked menu frames must never overlap vertically")
        XCTAssertLessThan(frames[1].maxY, frames[2].minY, "Stacked menu frames must never overlap vertically")
    }

    func testKeyboardResidualGaugeHUDAndSourceROIPeakDetection() {
        let letterboxedOut = CGRect(x: 0.15, y: 0.0, width: 0.70, height: 1.0)
        let fullSource = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 1.0)

        // 1. Stray fragment "CD AB" inside virtual keyboard zone and "ANGE TITI" gauge HUD must be filtered,
        //    while legitimate prompt maps separate `sourceNormalizedBox` vs `overlayNormalizedBox`.
        let lines: [RBRecognizedLine] = [
            RBRecognizedLine(
                text: "ANGEL TITI",
                confidence: 0.78,
                screenNormalizedBox: CGRect(x: 0.02, y: 0.04, width: 0.20, height: 0.05),
                screenIndex: 0,
                screenOutputRect: letterboxedOut,
                screenSourceRect: fullSource
            ),
            RBRecognizedLine(
                text: "Please enter Master's name.",
                confidence: 0.94,
                screenNormalizedBox: CGRect(x: 0.14, y: 0.18, width: 0.70, height: 0.06),
                screenIndex: 0,
                screenOutputRect: letterboxedOut,
                screenSourceRect: fullSource
            ),
            RBRecognizedLine(
                text: "CD AB",
                confidence: 0.85,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.48, width: 0.16, height: 0.05),
                screenIndex: 0,
                screenOutputRect: letterboxedOut,
                screenSourceRect: fullSource
            ),
            RBRecognizedLine(
                text: "E F G H I J K L M",
                confidence: 0.90,
                screenNormalizedBox: CGRect(x: 0.33, y: 0.48, width: 0.50, height: 0.05),
                screenIndex: 0,
                screenOutputRect: letterboxedOut,
                screenSourceRect: fullSource
            ),
            RBRecognizedLine(
                text: "N O P Q R S T U V W X Y Z",
                confidence: 0.90,
                screenNormalizedBox: CGRect(x: 0.16, y: 0.56, width: 0.68, height: 0.05),
                screenIndex: 0,
                screenOutputRect: letterboxedOut,
                screenSourceRect: fullSource
            ),
        ]
        let grouped = RBTranslationTextGrouper.group(lines: lines)
        XCTAssertEqual(grouped.count, 1, "Only prompt must remain (no ANGEL TITI, no CD AB), got: \(grouped.map(\.text))")
        XCTAssertEqual(grouped[0].text, "Please enter Master's name.")
        XCTAssertEqual(grouped[0].sourceNormalizedBox.origin.x, 0.14, accuracy: 0.001)
        XCTAssertEqual(grouped[0].overlayNormalizedBox.origin.x, 0.15 + 0.14 * 0.70, accuracy: 0.001)

        // 2. Peak-aware 3x3 signature detects a small crisp word disappearing on black background.
        let detector = RBTranslationChangeDetector()
        let withWord = renderSyntheticDialogueImage(lines: ["Fight"], size: CGSize(width: 640, height: 360))
        let emptyDark = renderSyntheticDialogueImage(lines: [], size: CGSize(width: 640, height: 360))
        let sigWithWord = detector.signature(from: withWord)!
        let sigEmpty = detector.signature(from: emptyDark)!
        XCTAssertEqual(sigWithWord.peakGrid.count, sigWithWord.grid.count)
        let wordROI = CGRect(x: 0.06, y: 0.30, width: 0.22, height: 0.14)
        XCTAssertTrue(
            RBTranslationChangeDetector.hasROIChanged(
                previous: sigWithWord,
                current: sigEmpty,
                normalizedBox: wordROI
            ),
            "Peak-aware 3x3 ROI signature must immediately detect short word removal on black background"
        )
    }

    func testStabilizerPreservesReadingOrderRegardlessOfAreaAndClearsStaleOnSceneReplace() {
        var stabilizer = RBTranslationStabilizer(graceMissingPasses: 1)
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // Small top option ("Débutant") + much larger bottom option ("Paramètres avancés"):
        // deduplication must NEVER reorder bottom before top (critical for `.subtitles` reading order!).
        let topSmall = RBTranslatedTextBlock(
            stableID: "b0",
            sourceText: "Beginner",
            translatedText: "Débutant",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.40, y: 0.30, width: 0.16, height: 0.04),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false
        )
        let bottomLarge = RBTranslatedTextBlock(
            stableID: "b1",
            sourceText: "Advanced Settings",
            translatedText: "Paramètres avancés",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.20, y: 0.50, width: 0.60, height: 0.08),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false
        )
        let ordered = stabilizer.update(with: [bottomLarge, topSmall])
        XCTAssertEqual(ordered.map(\.translatedText), ["Débutant", "Paramètres avancés"])

        // Authoritative scene replacement (`clearImmediatelyOnEmpty: true` or `forceReplace: true`)
        // with a new block elsewhere on screen MUST immediately drop non-overlapping stale blocks.
        let newDialogue = RBTranslatedTextBlock(
            stableID: "b2",
            sourceText: "Welcome!",
            translatedText: "Bienvenue !",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.10, y: 0.75, width: 0.80, height: 0.15),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false
        )
        let replaced = stabilizer.update(with: [newDialogue], clearImmediatelyOnEmpty: true, forceReplace: false)
        XCTAssertEqual(replaced.count, 1)
        XCTAssertEqual(replaced.first?.translatedText, "Bienvenue !")

        // ALL-CAPS 2-word left-aligned settings menu items stay separated.
        let capsMenu = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "CONTROLLER CONFIG", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.15, y: 0.30, width: 0.42, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "GRAPHICS OPTIONS", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.15, y: 0.37, width: 0.40, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(capsMenu.map(\.text), ["CONTROLLER CONFIG", "GRAPHICS OPTIONS"])
    }

    func testAnamorphicHiResTargetDimensionsAndSharpBilinearMetalOCR() async {
        // 1. Anamorphic 240p double-width retro modes recover natural 4:3 vertical height.
        let snesHiRes = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 512, sourceHeight: 224, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(snesHiRes.width, 768)
        XCTAssertEqual(snesHiRes.height, 672)

        let ps1HiRes = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 640, sourceHeight: 240, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(ps1HiRes.width, 768)
        XCTAssertEqual(ps1HiRes.height, 576)

        let saturnHiRes = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 704, sourceHeight: 240, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(saturnHiRes.width, 768)
        XCTAssertEqual(saturnHiRes.height, 524)

        // 2. True widescreen / 3:2 handhelds and HD consoles must NEVER be height-doubled.
        let psp = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 480, sourceHeight: 272, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(psp.width, 768)
        XCTAssertEqual(psp.height, 434)

        let gba = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 240, sourceHeight: 160, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(gba.width, 768)
        XCTAssertEqual(gba.height, 512)

        let hd = RBTranslationMetalCapture.targetDimensions(
            sourceWidth: 1920, sourceHeight: 1080, minDimension: 768, maxDimension: 1024
        )
        XCTAssertEqual(hd.width, 1024)
        XCTAssertEqual(hd.height, 576)

        // 3. Real Metal sharp-bilinear upscale of an anamorphic 512x224 SNES Mode 5 dialogue frame
        //    with a short lowercase trailing line ("lost strength.") -> real Apple Vision OCR.
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let hiResSize = CGSize(width: 512, height: 224)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: hiResSize, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: hiResSize))
            // Simulate anamorphic 1:2 half-height pixels drawn into 512x224 Mode 5 framebuffer.
            ctx.cgContext.saveGState()
            ctx.cgContext.scaleBy(x: 1.0, y: 0.5)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("help you recover your" as NSString).draw(at: CGPoint(x: 44, y: 310), withAttributes: attrs)
            ("lost strength." as NSString).draw(at: CGPoint(x: 44, y: 344), withAttributes: attrs)
            ctx.cgContext.restoreGState()
        }
        guard let cg = img.cgImage else { return }
        var bgra = [UInt8](repeating: 0, count: 512 * 224 * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let cgCtx = CGContext(
            data: &bgra, width: 512, height: 224, bitsPerComponent: 8,
            bytesPerRow: 512 * 4, space: cs, bitmapInfo: bitmapInfo
        ) else { return }
        cgCtx.draw(cg, in: CGRect(x: 0, y: 0, width: 512, height: 224))

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 512, height: 224, mipmapped: false
        )
        desc.usage = [.shaderRead]
        guard let tex = device.makeTexture(descriptor: desc) else { return }
        tex.replace(
            region: MTLRegionMake2D(0, 0, 512, 224),
            mipmapLevel: 0,
            withBytes: bgra,
            bytesPerRow: 512 * 4
        )

        let capture = RBTranslationMetalCapture(minDimension: 768, maxDimension: 1024)
        let frame: RBTranslationCapturedFrame = await withCheckedContinuation { cont in
            capture.captureAsync(
                texture: tex,
                screens: [.fullScreen],
                verticallyFlipped: false,
                forceRefresh: true
            ) { cont.resume(returning: $0) }
        }
        if case let .pixelBuffer(pb) = frame.payload {
            XCTAssertEqual(CVPixelBufferGetWidth(pb), 768)
            XCTAssertEqual(CVPixelBufferGetHeight(pb), 672)
            let ocr = RBTranslationVisionEngine().recognize(
                pixelBuffer: pb,
                screens: frame.screens,
                preferredSourceLanguage: "en",
                useFastRecognition: false,
                verticallyFlipped: false,
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            )
            let joined = ocr.lines.map(\.text).joined(separator: " ").lowercased()
            XCTAssertTrue(
                joined.contains("lost") && joined.contains("strength"),
                "Anamorphic 512x224 sharp-bilinear capture should recognize lowercase trailing line, got: \(joined)"
            )
        }
        capture.releaseResources()
    }

    func testGameplayHUDSuppressionAndMenuPreservation() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let topWideHUD = CGRect(x: 0.04, y: 0.02, width: 0.56, height: 0.12)
        let topRow1HUD = CGRect(x: 0.04, y: 0.02, width: 0.42, height: 0.07)
        let topRow2HUD = CGRect(x: 0.04, y: 0.09, width: 0.30, height: 0.08)
        let bottomStripHUD = CGRect(x: 0.05, y: 0.92, width: 0.45, height: 0.05)

        // All real ActRaiser Action/Sim HUD strips and generic arcade/diagnostic HUDs MUST be suppressed.
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("[ACT] ♥x03 TIME 299 SCORE 0", overlayBox: topWideHUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("CACTJ x83 TIME 299 PLAYER 0000000I", overlayBox: topWideHUD, lineCount: 2))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("CACTJ PLAYER ODI", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("x03 TIME 269", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("ACT.", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("ACTOR PLAYER", overlayBox: topRow2HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("PLAYER", overlayBox: topRow2HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("PLAYER OR", overlayBox: topRow2HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("ACTA X03 TIME 260 PLAYER WIL", overlayBox: topWideHUD, lineCount: 2))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("CACTJ x02 TIME 300 PLAYER 00000", overlayBox: topWideHUD, lineCount: 2))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("FPS 50.0 100 %", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("RAM 621,2 Mo", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("JIT off", overlayBox: topRow2HUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("SCORE 001250", overlayBox: bottomStripHUD, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("タイム 299", overlayBox: topRow1HUD, lineCount: 1))

        // Legitimate top menus, prompts, center banners, and RPG status sheets MUST NEVER be suppressed.
        let topMenuBox = CGRect(x: 0.12, y: 0.10, width: 0.24, height: 0.05)
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("To Move", overlayBox: topMenuBox, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Fight", overlayBox: topMenuBox, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Fight monsters", overlayBox: topMenuBox, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Master's Status", overlayBox: topMenuBox, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Other", overlayBox: topMenuBox, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Player Select", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("STAGE SELECT", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("WORLD MAP", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("TIME ATTACK", overlayBox: topRow1HUD, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Please enter Master's name.", overlayBox: CGRect(x: 0.14, y: 0.18, width: 0.70, height: 0.06), lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("READY!", overlayBox: CGRect(x: 0.40, y: 0.45, width: 0.20, height: 0.06), lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("ACT-1", overlayBox: CGRect(x: 0.40, y: 0.42, width: 0.20, height: 0.06), lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("LV 01", overlayBox: CGRect(x: 0.32, y: 0.28, width: 0.14, height: 0.045), lineCount: 1))

        // Action gameplay screen with full top HUD + center "READY!" keeps ONLY "READY!".
        let actionLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "[ACT] x03 TIME 299 SCORE 0", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.05, y: 0.02, width: 0.82, height: 0.06), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "PLAYER", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.05, y: 0.10, width: 0.16, height: 0.06), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "0000000I", confidence: 0.70, screenNormalizedBox: CGRect(x: 0.24, y: 0.10, width: 0.22, height: 0.06), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "READY!", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.40, y: 0.45, width: 0.20, height: 0.06), screenIndex: 0, screenOutputRect: full),
        ]
        let actionBlocks = RBTranslationTextGrouper.group(lines: actionLines)
        XCTAssertEqual(actionBlocks.map(\.text), ["READY!"])

        // Title-Case menu toggles ending in prepositions ("Sound On" / "Music Off") stay separate.
        let toggleMenu = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "Sound On", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.35, y: 0.40, width: 0.26, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Music Off", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.35, y: 0.48, width: 0.28, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(toggleMenu.map(\.text), ["Sound On", "Music Off"])
    }

    func testAllCapsNormalizationAndTransitiveReadingOrder() {
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("FILLMORE"), "Fillmore")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("ACT-1"), "Act-1")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("ALL RIGHTS RESERVED"), "All rights reserved")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("COPYRIGHT 1990 ENIX/QUINTET"), "Copyright 1990 Enix/Quintet")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("PRESS B BUTTON"), "Press B button")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("PRESS A BUTTON"), "Press A button")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("FINAL FANTASY III"), "Final fantasy III")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("HP 08"), "HP 08")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("Story mode"), "Story mode")

        // Mixed-height same-row fragments fed out of order must always assemble in strict left-to-right,
        // top-to-bottom reading order (never inverting "Press Y Button" / "to cancel any letter").
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let mixedOrder: [RBRecognizedLine] = [
            RBRecognizedLine(text: "any letter", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.44, y: 0.752, width: 0.24, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Button", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.36, y: 0.680, width: 0.18, height: 0.052), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "to cancel", confidence: 0.87, screenNormalizedBox: CGRect(x: 0.18, y: 0.742, width: 0.23, height: 0.044), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press Y", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.18, y: 0.684, width: 0.16, height: 0.048), screenIndex: 0, screenOutputRect: full),
        ]
        let grouped = RBTranslationTextGrouper.group(lines: mixedOrder)
        XCTAssertEqual(grouped.count, 1)
        XCTAssertEqual(grouped[0].text, "Press Y Button to cancel any letter")
    }

    func testMidScrollTimeoutDoesNotLockAndExpandingDialogueUnlocksPartialLock() async {
        func renderBox(lines: [String]) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                var y: CGFloat = 180
                for line in lines {
                    (line as NSString).draw(at: CGPoint(x: 48, y: y), withAttributes: attrs)
                    y += 40
                }
            }.cgImage!
        }

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("provisional_expand.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.5,
            maxMotionWaitSeconds: 0.6
        )

        // Part 1: Expanding dialogue unlocks an earlier partial lock when a trailing line appears.
        let partialImg = renderBox(lines: ["I am the Angel sent to"])
        let resPartial = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: partialImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertEqual(resPartial?.count, 1)

        // Next frame after outsideRescanInterval adds the trailing line ("lost strength.") below the locked line.
        let fullDialogueImg = renderBox(lines: ["I am the Angel sent to", "recover your lost strength."])
        let resExpanded = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: fullDialogueImg, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false)
        )
        // If row 1's box triggered settle debounce, send one identical settled frame; otherwise t=2.0 already updated.
        let resSettled = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: fullDialogueImg, screens: [.fullScreen], capturedAtUptime: 2.25, forceRefresh: false)
        )
        let finalText = (resSettled ?? resExpanded)?.first?.translatedText.lowercased() ?? ""
        XCTAssertTrue(
            finalText.contains("strength"),
            "Expanding dialogue must unlock stale partial lock and include trailing line, got: \(finalText)"
        )

        // Part 2: Mid-scroll timeout emits a provisional result WITHOUT locking, so the next settled frame replaces it!
        let scroll1 = renderBox(lines: ["Press B Button to enter"])
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: scroll1, screens: [.fullScreen], capturedAtUptime: 5.0, forceRefresh: false)
        )
        let scroll2 = renderBox(lines: ["Press B Button to enter", "any letter"])
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: scroll2, screens: [.fullScreen], capturedAtUptime: 5.3, forceRefresh: false)
        )
        // At t=5.8 (> maxMotionWaitSeconds=0.6 from t=5.0), frame STILL changes -> provisional pass (must NOT lock!).
        let scroll3 = renderBox(lines: ["Press B Button to enter", "any letter you"])
        let provisional = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: scroll3, screens: [.fullScreen], capturedAtUptime: 5.8, forceRefresh: false)
        )
        XCTAssertNotNil(provisional)

        // Next frame finishes scrolling cleanly at t=6.05 -> because provisional did NOT lock, this immediately
        // replaces the mid-scroll reading with the crisp final dialogue!
        let settledClean = renderBox(lines: ["Press B Button to enter", "any letter you select."])
        let finalClean = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: settledClean, screens: [.fullScreen], capturedAtUptime: 6.05, forceRefresh: false)
        )
        XCTAssertNotNil(finalClean, "First settled frame after a mid-scroll timeout must replace the provisional read")
        XCTAssertTrue(
            finalClean?.first?.translatedText.lowercased().contains("select") ?? false,
            "Clean settled frame must carry complete text, got: \(finalClean?.first?.translatedText ?? "nil")"
        )

        // Subsequent identical frame at t=6.30 is now cleanly locked and skips OCR!
        let skippedAfterLock = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: settledClean, screens: [.fullScreen], capturedAtUptime: 6.30, forceRefresh: false)
        )
        XCTAssertNil(skippedAfterLock, "Once settled and locked, identical frames must skip OCR")
    }

    func testMenuSeparationPreventsContinueActionModeFusionAndPreservesDifficultyMenu() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Centered vertical menu ("Story mode" / "▶ Continue" / "action mode") with slightly touching
        //    vertical padding boxes AND OCR-lowercased "action mode" MUST remain 3 separate menu items
        //    sharing one menuGroupID — NEVER fused into "Continue action mode".
        let titleMenuLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Story mode", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.36, y: 0.54, width: 0.28, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "▶ Continue", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.37, y: 0.592, width: 0.25, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "action mode", confidence: 0.87, screenNormalizedBox: CGRect(x: 0.35, y: 0.644, width: 0.30, height: 0.055), screenIndex: 0, screenOutputRect: full),
            // Fragmentary bottom copyright stubs must be dropped, while complete notices stay distinct.
            RBRecognizedLine(text: "ALL", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.20, y: 0.78, width: 0.09, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "COPYRIGHT", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.12, y: 0.83, width: 0.18, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "LICENSED BY NINTENDO", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.24, y: 0.89, width: 0.52, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let (titleBlocks, titleDiag) = RBTranslationTextGrouper.groupDetailed(lines: titleMenuLines)
        XCTAssertEqual(titleBlocks.map(\.text), ["Story mode", "▶ Continue", "action mode"])
        XCTAssertNotNil(titleBlocks[0].menuGroupID)
        XCTAssertEqual(titleBlocks[0].menuGroupID, titleBlocks[1].menuGroupID)
        XCTAssertEqual(titleBlocks[1].menuGroupID, titleBlocks[2].menuGroupID)
        XCTAssertGreaterThanOrEqual(titleDiag.menuItemsSeparated, 3)
        XCTAssertGreaterThanOrEqual(titleDiag.rejectedHUD, 3)

        // 2. Yes / No vertical choice menu & top mixed-case headers at moderate confidence must survive.
        let choiceAndHeaderLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "To Move", confidence: 0.54, screenNormalizedBox: CGRect(x: 0.58, y: 0.07, width: 0.22, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Log", confidence: 0.52, screenNormalizedBox: CGRect(x: 0.14, y: 0.09, width: 0.10, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Yes", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.64, y: 0.36, width: 0.12, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "No", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.64, y: 0.44, width: 0.10, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        let choiceBlocks = RBTranslationTextGrouper.group(lines: choiceAndHeaderLines)
        XCTAssertTrue(choiceBlocks.contains { $0.text == "To Move" })
        XCTAssertTrue(choiceBlocks.contains { $0.text == "Log" })
        XCTAssertTrue(choiceBlocks.contains { $0.text == "Yes" })
        XCTAssertTrue(choiceBlocks.contains { $0.text == "No" })

        // 3. End-to-end Difficulty screen ("Beginner" / "Normal" / "Expert") in AUTO source -> FR target:
        //    must NOT abort as French cognates and must emit all 3 aligned options ("Débutant", "Normal", "Expert").
        let size = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let diffImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            var y: CGFloat = 110
            for word in ["Beginner", "Normal", "Expert"] {
                let w = (word as NSString).size(withAttributes: attrs).width
                (word as NSString).draw(at: CGPoint(x: (size.width - w) * 0.5, y: y), withAttributes: attrs)
                y += 52
            }
        }.cgImage!

        let translator = RealisticFlatteningTranslator()
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("difficulty_auto.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "auto"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: translator,
            cache: cache,
            metrics: metrics
        )
        await worker.updateInstalledSourceLanguages(["en"], forTarget: "fr")
        let diffResult = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: diffImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        let orderedDiff = (diffResult ?? []).sorted { $0.overlayNormalizedBox.minY < $1.overlayNormalizedBox.minY }
        XCTAssertEqual(
            orderedDiff.map(\.translatedText),
            ["Débutant", "Normal", "Expert"],
            "Auto EN->FR difficulty menu must translate Beginner and keep aligned sibling Normal/Expert, got: \(orderedDiff.map(\.translatedText))"
        )
        XCTAssertNotNil(orderedDiff.first?.menuGroupID)
        XCTAssertEqual(orderedDiff[0].menuGroupID, orderedDiff[1].menuGroupID)
        XCTAssertEqual(orderedDiff[1].menuGroupID, orderedDiff[2].menuGroupID)
    }

    func testCursorMovementDetectionAndBlinkingIndicatorImmunityAndDirtyROI() {
        func renderMenuWithCursor(cursorY: CGFloat) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 24, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                ("Beginner" as NSString).draw(at: CGPoint(x: 260, y: 140), withAttributes: attrs)
                ("Normal" as NSString).draw(at: CGPoint(x: 268, y: 185), withAttributes: attrs)
                ("Expert" as NSString).draw(at: CGPoint(x: 272, y: 230), withAttributes: attrs)
                // Small 14x14 crisp white selection cursor triangle/square.
                UIColor.white.setFill()
                ctx.fill(CGRect(x: 224, y: cursorY, width: 14, height: 14))
            }.cgImage!
        }

        let detector = RBTranslationChangeDetector()
        let sigNormal = detector.signature(from: renderMenuWithCursor(cursorY: 192))!
        let sigExpert = detector.signature(from: renderMenuWithCursor(cursorY: 237))!

        // Moving only the tiny selection cursor MUST register as a meaningful change via peakGrid
        // AND report a compact localized dirty bounding box (< 20% of screen area).
        XCTAssertTrue(
            RBTranslationChangeDetector.hasMeaningfulChange(
                previous: sigNormal,
                current: sigExpert,
                activeNormalizedROIs: []
            ),
            "Moving a tiny menu cursor must NOT be silently skipped"
        )
        let dirtyBox = RBTranslationChangeDetector.changedBoundingBox(previous: sigNormal, current: sigExpert)
        XCTAssertNotNil(dirtyBox)
        if let dirtyBox {
            XCTAssertLessThan(dirtyBox.width * dirtyBox.height, 0.20, "Cursor move dirty ROI must stay localized")
        }

        // Conversely, a blinking bottom-center prompt arrow inside a large static dialogue ROI
        // MUST be classified as `isIsolatedBottomIndicatorBlink == true` so static dialogues stay locked!
        var gridA = [UInt8](repeating: 15, count: 32 * 32)
        var peakA = [UInt8](repeating: 15, count: 32 * 32)
        for gy in 20...28 {
            for gx in 5...26 {
                gridA[gy * 32 + gx] = 60
                peakA[gy * 32 + gx] = 220
            }
        }
        var gridB = gridA
        var peakB = peakA
        // Toggle only 2 bottom-center cells (gy == 28, gx == 15..16).
        gridB[28 * 32 + 15] = 200
        peakB[28 * 32 + 15] = 255
        gridB[28 * 32 + 16] = 200
        peakB[28 * 32 + 16] = 255

        let sigDlgA = RBTranslationChangeDetector.Signature(grid: gridA, peakGrid: peakA, gridWidth: 32, gridHeight: 32)
        let sigDlgB = RBTranslationChangeDetector.Signature(grid: gridB, peakGrid: peakB, gridWidth: 32, gridHeight: 32)
        let dialogueROI = CGRect(x: 5.0 / 32.0, y: 20.0 / 32.0, width: 22.0 / 32.0, height: 9.0 / 32.0)
        let change = RBTranslationChangeDetector.measureROIChange(
            previous: sigDlgA,
            current: sigDlgB,
            normalizedBox: dialogueROI
        )
        XCTAssertTrue(
            change.isIsolatedBottomIndicatorBlink,
            "Isolated bottom-center prompt arrow blink inside large dialogue box must be recognized"
        )
    }

    func testOCRCandidateScoringButtonPreservationAndTightLineNonScrambling() {
        // 1. Multi-candidate selector rejects internal case noise ("StarART") & digit button confusion ("1 Button").
        let startCandidates: [(text: String, confidence: Float)] = [
            ("Press StarART Button", 0.78),
            ("Press START Button", 0.72),
        ]
        XCTAssertEqual(RBTranslationVisionEngine.selectBestCandidateIndex(from: startCandidates), 1)

        let buttonCandidates: [(text: String, confidence: Float)] = [
            ("Press 1 Button", 0.76),
            ("Press Y Button", 0.72),
        ]
        XCTAssertEqual(RBTranslationVisionEngine.selectBestCandidateIndex(from: buttonCandidates), 1)

        XCTAssertTrue(RBTranslationVisionEngine.hasSuspiciousInternalCasing("StarART"))
        XCTAssertTrue(RBTranslationVisionEngine.hasSuspiciousInternalCasing("nEt"))
        XCTAssertTrue(RBTranslationVisionEngine.hasSuspiciousInternalCasing("BuTtOn"))
        XCTAssertFalse(RBTranslationVisionEngine.hasSuspiciousInternalCasing("START"))
        XCTAssertFalse(RBTranslationVisionEngine.hasSuspiciousInternalCasing("ActRaiser"))
        XCTAssertFalse(RBTranslationVisionEngine.hasSuspiciousInternalCasing("PlayStation"))
        XCTAssertFalse(RBTranslationVisionEngine.hasSuspiciousInternalCasing("RewindBox"))

        // 2. Inline single-letter controller buttons ("Y", "B") with narrow boxes survive and rejoin cleanly,
        //    AND tightly stacked 6-line dialogue boxes with slight edge overlap NEVER scramble word order!
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let tightSixLineDialogue: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Press", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.660, width: 0.14, height: 0.044), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Y", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.355, y: 0.662, width: 0.008, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Button", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.398, y: 0.660, width: 0.16, height: 0.044), screenIndex: 0, screenOutputRect: full),
            // Next line slightly overlaps bottom of row 1 (y = 0.694 < 0.704) — horizontal-disjoint sort must NOT mix rows!
            RBRecognizedLine(text: "to cancel any letter", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.18, y: 0.694, width: 0.52, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "entry.", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.18, y: 0.724, width: 0.16, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press START Button", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.752, width: 0.50, height: 0.044), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "once you have created", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.18, y: 0.788, width: 0.58, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "your name.", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.18, y: 0.818, width: 0.28, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let blocks = RBTranslationTextGrouper.group(lines: tightSixLineDialogue)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(
            blocks[0].text,
            "Press Y Button to cancel any letter entry.\nPress START Button once you have created your name."
        )

        // 3. Localized contrast-enhanced ROI crop produces an aspect-boosted grayscale CGImage for Pass 2 OCR.
        let dialogueImg = renderSyntheticDialogueImage(lines: ["Press START Button", "record the progress"])
        let crop = RBTranslationVisionEngine.makeContrastEnhancedROICrop(
            from: .cgImage(dialogueImg),
            normalizedBufferROI: CGRect(x: 0.05, y: 0.28, width: 0.85, height: 0.36),
            verticallyFlipped: false
        )
        XCTAssertNotNil(crop)
        if let crop {
            XCTAssertGreaterThanOrEqual(crop.height, 150)
            let ocr = RBTranslationVisionEngine().recognize(
                cgImage: crop,
                screens: [.fullScreen],
                preferredSourceLanguage: "en",
                useFastRecognition: false,
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            )
            let recognized = ocr.lines.map(\.text).joined(separator: " ").lowercased()
            XCTAssertTrue(recognized.contains("start") && recognized.contains("progress"), "Enhanced crop OCR got: \(recognized)")
        }
    }

    @MainActor
    func testDialogueStabilityLockBlackTransitionHUDZeroReTranslationAndOverlayHarmonization() async throws {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Quality-gated stabilizer refuses to overwrite a validated clean Tanzra dialogue with
        //    corrupted OCR garbage even when similarity drops below 0.78.
        var stabilizer = RBTranslationStabilizer(graceMissingPasses: 1)
        let cleanTanzra = RBTranslatedTextBlock(
            stableID: "d0",
            sourceText: "This all came about because of a demon they call Tanzra, the one who sealed your power.",
            translatedText: "Tout cela est arrivé à cause d'un démon qu'ils appellent Tanzra, celui qui a scellé votre pouvoir.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.68, width: 0.68, height: 0.22),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4,
            fromCache: false,
            confidence: 0.90,
            qualityScore: 0.92
        )
        let p1 = stabilizer.update(with: [cleanTanzra])
        XCTAssertEqual(p1.count, 1)

        let corruptedPass = RBTranslatedTextBlock(
            stableID: "d0",
            sourceText: "Hein ost le scrensch demon call Tanzra sealed power",
            translatedText: "Hein ost le scrensch démon Tanzra pouvoir",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.68, width: 0.68, height: 0.22),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4,
            fromCache: false,
            confidence: 0.58,
            qualityScore: 0.44
        )
        let p2 = stabilizer.update(with: [corruptedPass])
        XCTAssertEqual(p2.count, 1)
        XCTAssertEqual(p2[0].translatedText, cleanTanzra.translatedText, "Low-quality OCR must never overwrite a validated dialogue")
        XCTAssertEqual(stabilizer.lastStableTranslationChanges, 0)

        // 2. End-to-end scene flow: Dialogue -> Black transition -> HUD-only gameplay must clear old dialogue,
        //    never resurrect it, never translate HUD counters, and log privacy-safe numeric diagnostics.
        let logURL = makeTempURL("diag_metrics.log")
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: logURL)
        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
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

        let dialogueFrame = renderSyntheticDialogueImage(lines: ["May luck be with you!"])
        let res1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: dialogueFrame, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertEqual(res1?.count, 1)
        XCTAssertEqual(mockTranslator.batchCalls, 1)

        // Black transition frame clears overlay immediately.
        let blackFrame = renderSyntheticDialogueImage(lines: [])
        let resBlack = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: blackFrame, screens: [.fullScreen], capturedAtUptime: 1.5, forceRefresh: false)
        )
        XCTAssertEqual(resBlack?.count, 0, "Black transition must clear previous dialogue immediately")

        // Action stage frame containing ONLY top HUD counters ("TIME 299", "SCORE 0", "PLAYER"):
        // must emit 0 blocks, 0 new translator calls, and NEVER resurrect old dialogue!
        let hudOnlySize = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let hudOnlyImg = UIGraphicsImageRenderer(size: hudOnlySize, format: fmt).image { ctx in
            UIColor(red: 0.12, green: 0.20, blue: 0.35, alpha: 1.0).setFill()
            ctx.fill(CGRect(origin: .zero, size: hudOnlySize))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 20, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("[ACT] x03 TIME 299 SCORE 0" as NSString).draw(at: CGPoint(x: 24, y: 10), withAttributes: attrs)
            ("PLAYER" as NSString).draw(at: CGPoint(x: 24, y: 34), withAttributes: attrs)
        }.cgImage!
        let resHUD = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: hudOnlyImg, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false)
        )
        XCTAssertTrue(resHUD?.isEmpty ?? true, "HUD-only action frame must stay empty, got: \(resHUD?.map(\.translatedText) ?? [])")
        XCTAssertEqual(mockTranslator.batchCalls, 1, "HUD-only action frame must trigger zero translation calls")

        metrics.flushNow(reason: "seg7_test")
        let logged = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(logged.contains("rej_hud="))
        XCTAssertTrue(logged.contains("rej_lowq="))
        XCTAssertTrue(logged.contains("merged="))
        XCTAssertTrue(logged.contains("menu_sep="))
        XCTAssertTrue(logged.contains("locked="))
        XCTAssertTrue(logged.contains("roi_passes="))
        XCTAssertTrue(logged.contains("retries="))
        XCTAssertTrue(logged.contains("stable_drift="))
        XCTAssertFalse(logged.contains("May luck"), "Metrics journal must remain strictly private")

        // 3. Overlay view harmonizes sibling menu group fonts and preserves non-overlapping bounds.
        let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 844, height: 390))
        let menuBlocks: [RBTranslatedTextBlock] = [
            RBTranslatedTextBlock(
                stableID: "m0", sourceText: "Story mode", translatedText: "Mode histoire",
                targetLanguage: "fr", isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.38, y: 0.52, width: 0.24, height: 0.06),
                screenIndex: 0, screenOutputRect: full, lineCount: 1, fromCache: false,
                textAlignment: .center, menuGroupID: "s0_vmenu_0"
            ),
            RBTranslatedTextBlock(
                stableID: "m1", sourceText: "Continue", translatedText: "Continuer",
                targetLanguage: "fr", isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.40, y: 0.60, width: 0.20, height: 0.06),
                screenIndex: 0, screenOutputRect: full, lineCount: 1, fromCache: false,
                textAlignment: .center, menuGroupID: "s0_vmenu_0"
            ),
            RBTranslatedTextBlock(
                stableID: "m2", sourceText: "Action mode", translatedText: "Mode action",
                targetLanguage: "fr", isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.37, y: 0.68, width: 0.26, height: 0.06),
                screenIndex: 0, screenOutputRect: full, lineCount: 1, fromCache: false,
                textAlignment: .center, menuGroupID: "s0_vmenu_0"
            ),
        ]
        overlay.update(blocks: menuBlocks, settings: settings)
        overlay.layoutIfNeeded()
        let frames = RBTranslationOverlayView.computeOverlayFrames(for: menuBlocks, in: overlay.bounds)
        XCTAssertEqual(frames.count, 3)
        XCTAssertLessThan(frames[0].maxY, frames[1].minY)
        XCTAssertLessThan(frames[1].maxY, frames[2].minY)

        // 4. Vertically flipped OpenGL buffers produce top-left display-oriented change signatures,
        //    and dual-screen buffer ROIs map cleanly into the intersecting screen's local coordinates.
        let flipSize = CGSize(width: 128, height: 128)
        let flipFmt = UIGraphicsImageRendererFormat()
        flipFmt.scale = 1.0
        flipFmt.opaque = true
        let topWhiteImg = UIGraphicsImageRenderer(size: flipSize, format: flipFmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: flipSize))
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 128, height: 32))
        }.cgImage!
        let det = RBTranslationChangeDetector()
        let sigNormal = try XCTUnwrap(det.signature(from: topWhiteImg, verticallyFlipped: false))
        let sigFlipped = try XCTUnwrap(det.signature(from: topWhiteImg, verticallyFlipped: true))
        XCTAssertGreaterThan(Int(sigNormal.grid[0]), 200)
        XCTAssertLessThan(Int(sigNormal.grid[sigNormal.grid.count - 1]), 20)
        XCTAssertLessThan(Int(sigFlipped.grid[0]), 20)
        XCTAssertGreaterThan(Int(sigFlipped.grid[sigFlipped.grid.count - 1]), 200)

        let dsBottomScreen = RBTranslationScreenRegion(
            screenIndex: 1,
            sourceRect: CGRect(x: 0.0, y: 0.5, width: 1.0, height: 0.5),
            outputRect: CGRect(x: 0.0, y: 0.5, width: 1.0, height: 0.5)
        )
        let mappedLocal = RBTranslationVisionEngine.screenLocalROI(
            for: dsBottomScreen,
            bufferROI: CGRect(x: 0.1, y: 0.6, width: 0.8, height: 0.2)
        )
        let unpackedLocal = try XCTUnwrap(mappedLocal)
        XCTAssertEqual(unpackedLocal.minX, 0.1, accuracy: 0.001)
        XCTAssertEqual(unpackedLocal.minY, 0.2, accuracy: 0.001)
        XCTAssertEqual(unpackedLocal.width, 0.8, accuracy: 0.001)
        XCTAssertEqual(unpackedLocal.height, 0.4, accuracy: 0.001)
    }

    func testCrossRowWordStealingPreventionAndStaggeredTwoLineHeaders() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Tight-pitched 6-line dialogue where right-edge words on row 2 ("letter") and row 4 ("Button")
        //    are horizontally disjoint from shorter upper lines ("Press Y Button" and "entry.") and slightly
        //    overlap vertically at padding edges: strict co-linear row sorting MUST NEVER steal them upward!
        let disjointTightDialogue: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Press Y Button", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.18, y: 0.660, width: 0.34, height: 0.048), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "to cancel any", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.18, y: 0.692, width: 0.38, height: 0.038), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "letter", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.60, y: 0.688, width: 0.16, height: 0.034), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "entry.", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.724, width: 0.16, height: 0.038), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press START", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.750, width: 0.28, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Button", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.48, y: 0.746, width: 0.18, height: 0.040), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "once you have created", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.18, y: 0.788, width: 0.56, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "your name.", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.18, y: 0.818, width: 0.26, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let orderedBlocks = RBTranslationTextGrouper.group(lines: disjointTightDialogue)
        XCTAssertEqual(orderedBlocks.count, 1)
        XCTAssertEqual(
            orderedBlocks[0].text,
            "Press Y Button to cancel any letter entry.\nPress START Button once you have created your name."
        )

        // 2. Right-staggered 2-line title headers ("Sky Palace / Movement", "Progress / Log",
        //    "Message / Speed", "Fight / Monsters") merge into ONE unified single-segment phrase
        //    instead of splitting into 2 tiny offset bubbles.
        let staggeredPairs: [(top: (String, CGRect), bottom: (String, CGRect), expected: String)] = [
            (("Sky Palace", CGRect(x: 0.56, y: 0.07, width: 0.24, height: 0.045)),
             ("Movement", CGRect(x: 0.64, y: 0.118, width: 0.22, height: 0.045)),
             "Sky Palace Movement"),
            (("Progress", CGRect(x: 0.58, y: 0.07, width: 0.20, height: 0.045)),
             ("Log", CGRect(x: 0.68, y: 0.118, width: 0.10, height: 0.045)),
             "Progress Log"),
            (("Message", CGRect(x: 0.58, y: 0.07, width: 0.20, height: 0.045)),
             ("Speed", CGRect(x: 0.66, y: 0.118, width: 0.16, height: 0.045)),
             "Message Speed"),
            (("Fight", CGRect(x: 0.58, y: 0.07, width: 0.14, height: 0.045)),
             ("Monsters", CGRect(x: 0.64, y: 0.118, width: 0.22, height: 0.045)),
             "Fight Monsters"),
        ]
        for pair in staggeredPairs {
            let blocks = RBTranslationTextGrouper.group(lines: [
                RBRecognizedLine(text: pair.top.0, confidence: 0.90, screenNormalizedBox: pair.top.1, screenIndex: 0, screenOutputRect: full),
                RBRecognizedLine(text: pair.bottom.0, confidence: 0.90, screenNormalizedBox: pair.bottom.1, screenIndex: 0, screenOutputRect: full),
            ])
            XCTAssertEqual(blocks.count, 1, "Staggered title '\(pair.expected)' must unify into 1 block, got: \(blocks.map(\.text))")
            XCTAssertEqual(blocks.first?.text, pair.expected)
            XCTAssertEqual(blocks.first?.segments.count, 1, "Staggered title '\(pair.expected)' must stay 1 single translation segment")
        }
    }

    func testActionTopHUDSiblingSuppressionLegalFootersAndSpriteHallucination() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Action-stage top HUD mutations ("PLAYER did", "PLAYER dul", "PLAYER ! ! !", plus "[ACT]"
        //    misread as "Cactus"/"Milk" sitting right above PLAYER / beside TIME 270) MUST be suppressed.
        let topRow2 = CGRect(x: 0.04, y: 0.08, width: 0.30, height: 0.05)
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("PLAYER did", overlayBox: topRow2, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("PLAYER dul", overlayBox: topRow2, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("PLAYER ! ! !", overlayBox: topRow2, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("WORLD MAP", overlayBox: topRow2, lineCount: 1))
        XCTAssertFalse(RBTranslationTextGrouper.isGameplayHUD("Player Select", overlayBox: topRow2, lineCount: 1))

        let actionWithCorruptedTag: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Cactus", confidence: 0.76, screenNormalizedBox: CGRect(x: 0.04, y: 0.02, width: 0.12, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "x03 TIME 270 SCORE 2400", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.20, y: 0.02, width: 0.66, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "PLAYER did", confidence: 0.80, screenNormalizedBox: CGRect(x: 0.04, y: 0.08, width: 0.24, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertTrue(
            RBTranslationTextGrouper.group(lines: actionWithCorruptedTag).isEmpty,
            "Corrupted top-left [ACT] badge ('Cactus') and 'PLAYER did' in active HUD bar must be suppressed"
        )

        let actionWithMilkTag: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Milk", confidence: 0.72, screenNormalizedBox: CGRect(x: 0.04, y: 0.02, width: 0.09, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "PLAYER ! ! !", confidence: 0.79, screenNormalizedBox: CGRect(x: 0.04, y: 0.08, width: 0.22, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertTrue(
            RBTranslationTextGrouper.group(lines: actionWithMilkTag).isEmpty,
            "Corrupted top-left [ACT] badge ('Milk') above 'PLAYER ! ! !' must be suppressed"
        )

        // 2. Bottom title-screen legal/copyright footers MUST be suppressed while dialogue survives.
        let bottomBox = CGRect(x: 0.20, y: 0.82, width: 0.60, height: 0.04)
        XCTAssertTrue(RBTranslationTextGrouper.isFragmentaryCopyrightStub("ALL TRIPS RIGHTS RESERVED", screenBox: bottomBox))
        XCTAssertTrue(RBTranslationTextGrouper.isFragmentaryCopyrightStub("Right tute reserved", screenBox: bottomBox))
        XCTAssertTrue(RBTranslationTextGrouper.isFragmentaryCopyrightStub("BY NINTENDO", screenBox: bottomBox))
        XCTAssertTrue(RBTranslationTextGrouper.isFragmentaryCopyrightStub("COPYRIGHT 1990 ENIX/QUINTET", screenBox: bottomBox))
        XCTAssertTrue(RBTranslationTextGrouper.isFragmentaryCopyrightStub("© 1995 STUDIO CO., LTD.", screenBox: bottomBox))
        XCTAssertFalse(RBTranslationTextGrouper.isFragmentaryCopyrightStub("The sword is reserved for the hero.", screenBox: bottomBox))
        XCTAssertFalse(RBTranslationTextGrouper.isFragmentaryCopyrightStub("You were sent by the King.", screenBox: bottomBox))

        // 3. Tiny isolated floating mid-screen sprite hallucination ("Demi") must be suppressed,
        //    and stray low-confidence single letter ("Y") after "READY" must not corrupt "READY".
        let spriteAndDialogue: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Demi", confidence: 0.68, screenNormalizedBox: CGRect(x: 0.46, y: 0.45, width: 0.065, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "All of this came about because of Tanzra.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.72, height: 0.055), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(RBTranslationTextGrouper.group(lines: spriteAndDialogue).map(\.text), ["All of this came about because of Tanzra."])

        let bannerWithStrayY: [RBRecognizedLine] = [
            RBRecognizedLine(text: "READY", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.38, y: 0.44, width: 0.18, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Y", confidence: 0.56, screenNormalizedBox: CGRect(x: 0.57, y: 0.442, width: 0.020, height: 0.050), screenIndex: 0, screenOutputRect: full),
        ]
        let bannerBlocks = RBTranslationTextGrouper.group(lines: bannerWithStrayY)
        XCTAssertEqual(bannerBlocks.map(\.text), ["READY"])
    }

    @MainActor
    func testLocalizedProseCorruptionQualityGateAndProperNounProtection() async {
        // 1. Localized OCR corruption inside a long 18-word sentence ("y00 011 leed", "ACT-/")
        //    must NEVER be diluted into a high quality score!
        XCTAssertTrue(RBTranslationVisionEngine.hasLowercaseDigitCorruption("y00"))
        XCTAssertTrue(RBTranslationVisionEngine.hasLowercaseDigitCorruption("0ne"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("PS2"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("3DS"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("1st"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("60fps"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("Lv12"))
        XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption("x03"))

        let corruptedLongDialogue = "the one who sealed your power, y00 011 leed to rekindle the faith of the people across the land."
        let cleanLongDialogue = "the one who sealed your power, you will need to rekindle the faith of the people across the land."
        let badStruct = RBTranslationVisionEngine.structuralOCRQualityScore(text: corruptedLongDialogue, confidence: 0.86)
        let cleanStruct = RBTranslationVisionEngine.structuralOCRQualityScore(text: cleanLongDialogue, confidence: 0.86)
        XCTAssertLessThan(badStruct, 0.50, "Localized 'y00 011' inside long dialogue must drop structural quality strongly")
        XCTAssertGreaterThan(cleanStruct, 0.80)

        let spellScores = RBTranslationVisionEngine.evaluateSpellQualityOnMain(
            texts: [corruptedLongDialogue, cleanLongDialogue, "ACT-/"],
            languageCode: "en"
        )
        XCTAssertLessThanOrEqual(spellScores[0], 0.25, "Localized 'y00 011' must not be diluted by 16 clean words")
        XCTAssertGreaterThanOrEqual(spellScores[1], 0.90)
        XCTAssertLessThanOrEqual(spellScores[2], 0.45, "Trailing '-/' slash artifact must force Pass 2 retry")

        // 2. Standalone `<Honorific> <ALL-CAPS NAME>` preserves player name verbatim ("Sir COO" -> "[FR] Sir COO").
        let split1 = RBTranslationTextGrouper.splitHonorificAndAllCapsName("Sir COO")
        XCTAssertEqual(split1?.honorific, "Sir")
        XCTAssertEqual(split1?.name, "COO")
        XCTAssertEqual(split1?.trailingPunctuation, "")
        let split2 = RBTranslationTextGrouper.splitHonorificAndAllCapsName("Lord ACE,")
        XCTAssertEqual(split2?.honorific, "Lord")
        XCTAssertEqual(split2?.name, "ACE")
        XCTAssertEqual(split2?.trailingPunctuation, ",")
        XCTAssertNil(RBTranslationTextGrouper.splitHonorificAndAllCapsName("Master's Status"))

        // 3. Standalone unknown ALL-CAPS proper-noun banners ("FILLMORE", "HYRULE", "MIDGAR") are preserved
        //    untouched while real ALL-CAPS dictionary words ("CONTINUE", "FIGHT", "READY!", "ACT-1") still translate.
        XCTAssertTrue(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("FILLMORE", languageCode: "en"))
        XCTAssertTrue(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("HYRULE", languageCode: "en"))
        XCTAssertTrue(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("MIDGAR", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("CONTINUE", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("FIGHT", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("READY!", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("ACT-1", languageCode: "en"))

        // 4. End-to-end pipeline verification: "FILLMORE" banner makes 0 translator calls; "Sir COO"
        //    translates only "Sir" and re-attaches "COO" verbatim.
        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("proper_nouns.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics
        )

        let fillmoreImg = renderSyntheticDialogueImage(lines: ["FILLMORE"])
        let fillmoreRes = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: fillmoreImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertTrue(fillmoreRes?.isEmpty ?? true, "Standalone unknown ALL-CAPS place name 'FILLMORE' must stay untranslated, got: \(fillmoreRes?.map(\.translatedText) ?? [])")
        XCTAssertEqual(mockTranslator.batchCalls, 0, "Unknown ALL-CAPS proper noun must not invoke translator")

        let sirCooImg = renderSyntheticDialogueImage(lines: ["Sir COO"])
        let sirCooRes = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: sirCooImg, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: true)
        )
        XCTAssertEqual(sirCooRes?.count, 1)
        XCTAssertEqual(sirCooRes?.first?.translatedText, "[FR] Sir COO")
        XCTAssertEqual(mockTranslator.batchCalls, 1)
    }

    func testMetricsMonotonicOCRPassesOutsidePopupDetectionAndGameplayCadenceBackoff() async {
        // 1. Metrics journal must report true monotonic cumulative `ocrPasses` & `translationBatches`
        //    exceeding the 120-sample rolling percentile buffer cap!
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("monotonic.log"))
        for i in 0..<135 {
            metrics.recordPipelinePass(
                ocrMs: Double(100 + (i % 40)),
                translationMs: Double(20 + (i % 15)),
                endToEndMs: Double(130 + (i % 50)),
                hits: 1,
                misses: 1
            )
        }
        let snap = metrics.snapshot()
        XCTAssertEqual(snap.ocrPasses, 135, "ocrPasses must remain strictly cumulative beyond 120 samples")
        XCTAssertEqual(snap.translationBatches, 135, "translationBatches must remain strictly cumulative beyond 120 samples")
        XCTAssertGreaterThan(snap.ocrP50Ms, 0)

        // 2. Popup ("Yes" / "No") appearing during a skipped intermediate frame while a bottom dialogue is
        //    locked MUST be detected on the very next `outsideRescanIntervalSeconds` tick via `lastOutsideScannedSignature`.
        func renderDialogueWithOptionalPopup(showPopup: Bool, bgPhase: CGFloat) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.12, green: 0.22, blue: 0.45, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // Small bobbing sprite in middle-left.
                UIColor.yellow.setFill()
                ctx.fill(CGRect(x: 90, y: 120 + bgPhase, width: 22, height: 22))
                if showPopup {
                    UIColor.black.setFill()
                    ctx.fill(CGRect(x: 420, y: 90, width: 170, height: 100))
                    let popAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                        .foregroundColor: UIColor.white,
                    ]
                    ("Yes" as NSString).draw(at: CGPoint(x: 455, y: 100), withAttributes: popAttrs)
                    ("No" as NSString).draw(at: CGPoint(x: 455, y: 142), withAttributes: popAttrs)
                }
                // Static bottom dialogue box.
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 36, y: 245, width: 568, height: 95))
                let dlgAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                ("Would you like to save?" as NSString).draw(at: CGPoint(x: 56, y: 274), withAttributes: dlgAttrs)
            }.cgImage!
        }

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.75,
            maxMotionWaitSeconds: 0.80
        )

        // t=1.0: Lock bottom dialogue (no popup yet).
        let r1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderDialogueWithOptionalPopup(showPopup: false, bgPhase: 0), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertEqual(r1?.count, 1)

        // t=1.45: Popup appears while within outsideRescanInterval (0.45 < 0.75) -> skipped.
        let r2 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderDialogueWithOptionalPopup(showPopup: true, bgPhase: 6), screens: [.fullScreen], capturedAtUptime: 1.45, forceRefresh: false)
        )
        XCTAssertNil(r2)

        // t=1.90: Outside rescan interval elapsed (0.90 >= 0.75) with popup STILL static on screen.
        // Because `lastOutsideScannedSignature` preserved t=1.0, the dirty band encloses the Yes/No popup immediately!
        let r3 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderDialogueWithOptionalPopup(showPopup: true, bgPhase: 12), screens: [.fullScreen], capturedAtUptime: 1.90, forceRefresh: false)
        )
        let texts3 = (r3 ?? []).map(\.translatedText).joined(separator: " ")
        XCTAssertTrue(texts3.contains("Yes") && texts3.contains("No"), "Newly appeared Yes/No popup must be caught on next outside tick, got: \(texts3)")

        // 3. Consecutive HUD-only scrolling action frames increment `emptyGameplayStreak` so cadence backs off.
        func renderScrollingAction(offset: CGFloat) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.10, green: 0.18, blue: 0.30, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // Scrolling terrain blocks (changes frame pixels every tick, no readable text).
                UIColor(red: 0.25, green: 0.55, blue: 0.22, alpha: 1.0).setFill()
                for i in 0..<5 {
                    let x = (CGFloat(i) * 140.0 + offset).truncatingRemainder(dividingBy: size.width)
                    ctx.fill(CGRect(x: x, y: 240, width: 70, height: 110))
                }
            }.cgImage!
        }

        let backoffWorker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics
        )
        for step in 0..<4 {
            _ = await backoffWorker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderScrollingAction(offset: CGFloat(step * 45)),
                    screens: [.fullScreen],
                    capturedAtUptime: Double(10 + step),
                    forceRefresh: false
                )
            )
        }
        let streak = await backoffWorker.emptyGameplayStreak()
        XCTAssertGreaterThanOrEqual(streak, 3, "Repeated empty scrolling gameplay passes must accumulate backoff streak")
    }

    @MainActor
    func testSmashBrosCharacterSelectRosterSuppressionAndUsefulCommands() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Word-level Vision splitting separates fused portrait headers ("YOSHI KIRBY FOX")
        //    AND isolates "Total High Score" cleanly from trailing score digits ("00000001000" / "o00000001000t").
        let fusedRowSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "YOSHI", screenNormalizedBox: CGRect(x: 0.36, y: 0.33, width: 0.09, height: 0.032)),
            .init(text: "KIRBY", screenNormalizedBox: CGRect(x: 0.48, y: 0.33, width: 0.09, height: 0.032)),
            .init(text: "FOX", screenNormalizedBox: CGRect(x: 0.60, y: 0.33, width: 0.07, height: 0.032)),
        ]
        let splitRoster = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            fusedRowSamples,
            confidence: 0.90,
            screenIndex: 0,
            screenOutputRect: full
        )
        XCTAssertEqual(splitRoster.map(\.text), ["YOSHI", "KIRBY", "FOX"])

        let highScoreSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "Total", screenNormalizedBox: CGRect(x: 0.46, y: 0.83, width: 0.06, height: 0.035)),
            .init(text: "High", screenNormalizedBox: CGRect(x: 0.53, y: 0.83, width: 0.05, height: 0.035)),
            .init(text: "Score", screenNormalizedBox: CGRect(x: 0.59, y: 0.83, width: 0.07, height: 0.035)),
            .init(text: "o00000001000t", screenNormalizedBox: CGRect(x: 0.68, y: 0.83, width: 0.20, height: 0.035)),
        ]
        let splitScore = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            highScoreSamples,
            confidence: 0.88,
            screenIndex: 0,
            screenOutputRect: full
        )
        XCTAssertEqual(splitScore.map(\.text), ["Total High Score"])
        XCTAssertLessThan(splitScore[0].screenNormalizedBox.maxX, 0.67, "Score digits must stay completely uncovered")

        // 2. Simulated OCR on the full Super Smash Bros. Character Select screen:
        //    - Portrait grid (Mario, DK, Link, Samus / Yoshi, Kirby, Fox, Pikachu), TIME 5, 1P, and corrupted score are suppressed.
        //    - Useful controls ("1 Player Game", "BACK", "LEVEL :", "EASY", "STOCK :", "Total High Score") survive cleanly!
        let simulatedCharSelect: [RBRecognizedLine] = [
            RBRecognizedLine(text: "1 Player Game", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.27, y: 0.09, width: 0.21, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "TIME 5", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.56, y: 0.09, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "44 BACK", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.78, y: 0.09, width: 0.11, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "MARIO", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.37, y: 0.15, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "DK", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.48, y: 0.15, width: 0.05, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "LINK", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.59, y: 0.15, width: 0.07, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "SAMUS", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.69, y: 0.15, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "YOSHI", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.37, y: 0.32, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "KIRBY", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.48, y: 0.32, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "FOX", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.60, y: 0.32, width: 0.06, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "PIKACHU", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.69, y: 0.32, width: 0.10, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "1P", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.28, y: 0.52, width: 0.09, height: 0.06), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "LEVEL :", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.55, y: 0.63, width: 0.11, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "EASY", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.71, y: 0.63, width: 0.09, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "STOCK :", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.55, y: 0.72, width: 0.11, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Total High Score", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.46, y: 0.83, width: 0.21, height: 0.040), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Total High Score o00000001000t", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.46, y: 0.90, width: 0.40, height: 0.040), screenIndex: 0, screenOutputRect: full),
        ]
        let grouped = RBTranslationTextGrouper.group(lines: simulatedCharSelect)
        let texts = Set(grouped.map(\.text))
        XCTAssertTrue(texts.contains("1 Player Game"), "Expected 1 Player Game, got: \(texts)")
        XCTAssertTrue(texts.contains("BACK"), "Expected BACK (chevron stripped), got: \(texts)")
        XCTAssertTrue(texts.contains("LEVEL :"), "Expected LEVEL :, got: \(texts)")
        XCTAssertTrue(texts.contains("EASY"), "Expected EASY, got: \(texts)")
        XCTAssertTrue(texts.contains("STOCK :"), "Expected STOCK :, got: \(texts)")
        XCTAssertTrue(texts.contains("Total High Score"), "Expected isolated Total High Score, got: \(texts)")
        for forbidden in ["MARIO", "DK", "LINK", "SAMUS", "YOSHI", "KIRBY", "FOX", "PIKACHU", "TIME 5", "1P"] {
            XCTAssertFalse(texts.contains(forbidden), "Portrait/HUD '\(forbidden)' must not be overlaid: \(texts)")
        }
        XCTAssertFalse(grouped.contains { $0.text.contains("o00000001000t") }, "Corrupted score must be rejected")

        // 3. Contextual glossary resolves Stock -> Vies in Smash context, NOT in unrelated RPG shop context.
        let smashCtx = RBTranslationGlossary.Context(gameId: "NALE", gameTitle: "Super Smash Bros.", isMenuOrShortLabel: true, screenSiblingTexts: Array(texts))
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "1 Player Game", sourceLanguage: "en", targetLanguage: "fr", context: smashCtx), "Mode solo")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "BACK", sourceLanguage: "en", targetLanguage: "fr", context: smashCtx), "Retour")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "STOCK :", sourceLanguage: "en", targetLanguage: "fr", context: smashCtx), "Vies")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Total High Score", sourceLanguage: "en", targetLanguage: "fr", context: smashCtx), "Meilleur score total")

        let rpgShopCtx = RBTranslationGlossary.Context(gameId: "RPG_SHOP", gameTitle: "Dragon Quest", isMenuOrShortLabel: true, screenSiblingTexts: ["Buy", "Sell", "Stock"])
        XCTAssertNil(RBTranslationGlossary.lookupContextualUI(text: "Stock", sourceLanguage: "en", targetLanguage: "fr", context: rpgShopCtx))

        // 4. Clean source image end-to-end Vision OCR test: expected useful translations appear, zero portraits!
        let size = CGSize(width: 800, height: 600)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let cleanImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let topAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 28, weight: .bold), .foregroundColor: UIColor.systemYellow]
            let portraitAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 22, weight: .bold), .foregroundColor: UIColor.white]
            let optAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 26, weight: .bold), .foregroundColor: UIColor.white]

            ("1 Player Game" as NSString).draw(at: CGPoint(x: 40, y: 34), withAttributes: topAttrs)
            ("TIME 5" as NSString).draw(at: CGPoint(x: 360, y: 34), withAttributes: topAttrs)
            ("BACK" as NSString).draw(at: CGPoint(x: 640, y: 34), withAttributes: topAttrs)

            let row1 = [("MARIO", 90), ("DK", 240), ("LINK", 390), ("SAMUS", 540)]
            for (name, x) in row1 {
                (name as NSString).draw(at: CGPoint(x: CGFloat(x), y: 110), withAttributes: portraitAttrs)
            }
            let row2 = [("YOSHI", 90), ("KIRBY", 240), ("FOX", 390), ("PIKACHU", 540)]
            for (name, x) in row2 {
                (name as NSString).draw(at: CGPoint(x: CGFloat(x), y: 240), withAttributes: portraitAttrs)
            }

            ("LEVEL" as NSString).draw(at: CGPoint(x: 340, y: 385), withAttributes: optAttrs)
            ("EASY" as NSString).draw(at: CGPoint(x: 540, y: 385), withAttributes: optAttrs)
            ("STOCK" as NSString).draw(at: CGPoint(x: 340, y: 445), withAttributes: optAttrs)
            ("Total High Score 00000001000" as NSString).draw(at: CGPoint(x: 240, y: 520), withAttributes: optAttrs)
        }.cgImage!

        let mockTranslator = RealisticFlatteningTranslator()
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("smash_select.log")),
            gameId: "NALE",
            gameTitle: "Super Smash Bros."
        )
        let res = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: cleanImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        ) ?? []
        let outTexts = res.map(\.translatedText)
        XCTAssertTrue(outTexts.contains("Mode solo"), "Expected 'Mode solo', got: \(outTexts)")
        XCTAssertTrue(outTexts.contains("Retour"), "Expected 'Retour', got: \(outTexts)")
        XCTAssertTrue(outTexts.contains("Niveau"), "Expected 'Niveau', got: \(outTexts)")
        XCTAssertTrue(outTexts.contains("Facile"), "Expected 'Facile', got: \(outTexts)")
        XCTAssertTrue(outTexts.contains("Vies"), "Expected 'Vies', got: \(outTexts)")
        XCTAssertTrue(outTexts.contains("Meilleur score total"), "Expected 'Meilleur score total', got: \(outTexts)")
        for leaked in ["Link", "Lien", "Fox", "renard", "Mario", "DK", "Samus", "Yoshi", "Kirby", "Pikachu", "00000001000"] {
            XCTAssertFalse(
                outTexts.contains { $0.localizedCaseInsensitiveContains(leaked) },
                "Portrait/score '\(leaked)' must NOT appear in overlays: \(outTexts)"
            )
        }
    }

    @MainActor
    func testSmashBrosMainMenuWatermarkSeparationModeSelectAndFourIndependentChoices() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Word-level pixel prominence drops dim background logo words fused onto bright red choices
        //    (including olive/grey dark-on-black collage peaking at ~89/255 vs bright red ~250/255).
        let brightRed = RBTranslationVisionEngine.PixelProminence(p95MaxChannel: 245, contrastSpan: 220)
        let dimWatermark = RBTranslationVisionEngine.PixelProminence(p95MaxChannel: 89, contrastSpan: 88)
        let optionCollision = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            [
                .init(text: "OPTION", screenNormalizedBox: CGRect(x: 0.53, y: 0.47, width: 0.16, height: 0.055), prominence: brightRed),
                .init(text: "Smash", screenNormalizedBox: CGRect(x: 0.70, y: 0.48, width: 0.12, height: 0.055), prominence: dimWatermark),
                .init(text: "P", screenNormalizedBox: CGRect(x: 0.83, y: 0.48, width: 0.03, height: 0.055), prominence: dimWatermark),
            ],
            confidence: 0.88,
            screenIndex: 0,
            screenOutputRect: full
        )
        XCTAssertEqual(optionCollision.map(\.text), ["OPTION"])

        let vsCollision = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            [
                .init(text: "Se", screenNormalizedBox: CGRect(x: 0.56, y: 0.32, width: 0.04, height: 0.05), prominence: dimWatermark),
                .init(text: "VS", screenNormalizedBox: CGRect(x: 0.61, y: 0.32, width: 0.06, height: 0.05), prominence: brightRed),
                .init(text: "uper", screenNormalizedBox: CGRect(x: 0.68, y: 0.32, width: 0.08, height: 0.05), prominence: dimWatermark),
                .init(text: "MODE", screenNormalizedBox: CGRect(x: 0.69, y: 0.32, width: 0.12, height: 0.05), prominence: brightRed),
            ],
            confidence: 0.86,
            screenIndex: 0,
            screenOutputRect: full
        )
        XCTAssertEqual(vsCollision.map(\.text), ["VS MODE"])

        // 2. Text-only fallback rejects ",Oros", "Naz", "Mode Se VS uper", "OPTION Smash P", and JIT toast.
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish(",Oros"))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("JIT activé · Mupen64Plus-Next (dynarec)", overlayBox: CGRect(x: 0.35, y: 0.10, width: 0.42, height: 0.04)))
        let textDiags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: ["Naz", ",Oros", "Mode Se VS uper", "OPTION Smash P", "Mode Select"],
            languageCode: "en"
        )
        XCTAssertTrue(textDiags[0].hasSevereCorruption, "'Naz' must fail orthographic gate")
        XCTAssertTrue(textDiags[1].hasSevereCorruption, "',Oros' must fail orthographic gate")
        XCTAssertTrue(textDiags[2].hasSevereCorruption, "'Mode Se VS uper' must fail orthographic gate")
        XCTAssertTrue(textDiags[3].hasSevereCorruption, "'OPTION Smash P' must fail orthographic gate")
        XCTAssertFalse(textDiags[4].hasSevereCorruption, "'Mode Select' must pass cleanly")

        // 3. Tall 2-line "Mode / Select" unifies into ONE block while 4 diagonal menu choices stay distinct,
        //    and 3 stacked difficulty options ("Beginner / Normal / Expert") remain strictly separate!
        let menuLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Mode", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.25, y: 0.08, width: 0.22, height: 0.070), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Select", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.25, y: 0.16, width: 0.24, height: 0.070), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "1P MODE", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.72, y: 0.18, width: 0.18, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "VS MODE", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.62, y: 0.33, width: 0.18, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "OPTION", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.53, y: 0.48, width: 0.16, height: 0.055), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "DATA", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.43, y: 0.63, width: 0.12, height: 0.055), screenIndex: 0, screenOutputRect: full),
        ]
        let menuBlocks = RBTranslationTextGrouper.group(lines: menuLines)
        XCTAssertEqual(menuBlocks.map(\.text), ["Mode Select", "1P MODE", "VS MODE", "OPTION", "DATA"])
        XCTAssertEqual(menuBlocks[0].segments.count, 1)

        // 4. Clean source image WITH dim grey/olive background watermarks behind bright red foreground choices!
        let size = CGSize(width: 800, height: 600)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let menuImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // Dim dark-grey / dark-olive background logo watermarks (must be ignored by pixel prominence!).
            let wmGrey: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 40, weight: .black), .foregroundColor: UIColor(white: 0.22, alpha: 1.0)]
            let wmOlive: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34, weight: .bold), .foregroundColor: UIColor(red: 0.22, green: 0.26, blue: 0.08, alpha: 1.0)]
            ("SMASH" as NSString).draw(at: CGPoint(x: 560, y: 36), withAttributes: wmGrey)
            (",Bros" as NSString).draw(at: CGPoint(x: 620, y: 240), withAttributes: wmGrey)
            ("Super Smash Bros!" as NSString).draw(at: CGPoint(x: 530, y: 300), withAttributes: wmOlive)

            // Foreground 2-line blue title banner + 4 bright red diagonal menu choices.
            let titleAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 44, weight: .heavy), .foregroundColor: UIColor(red: 0.25, green: 0.55, blue: 0.95, alpha: 1.0)]
            let choiceAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 34, weight: .heavy), .foregroundColor: UIColor(red: 0.92, green: 0.12, blue: 0.12, alpha: 1.0)]
            ("Mode" as NSString).draw(at: CGPoint(x: 60, y: 45), withAttributes: titleAttrs)
            ("Select" as NSString).draw(at: CGPoint(x: 60, y: 98), withAttributes: titleAttrs)
            ("1P MODE" as NSString).draw(at: CGPoint(x: 560, y: 120), withAttributes: choiceAttrs)
            ("VS MODE" as NSString).draw(at: CGPoint(x: 470, y: 205), withAttributes: choiceAttrs)
            ("OPTION" as NSString).draw(at: CGPoint(x: 380, y: 295), withAttributes: choiceAttrs)
            ("DATA" as NSString).draw(at: CGPoint(x: 300, y: 390), withAttributes: choiceAttrs)
        }.cgImage!

        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: RealisticFlatteningTranslator(),
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("smash_menu.log")),
            gameId: "NALE",
            gameTitle: "Super Smash Bros."
        )
        let menuResult = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: menuImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        ) ?? []
        let rendered = menuResult.map(\.translatedText)
        XCTAssertTrue(rendered.contains("Sélection du mode"), "Expected 'Sélection du mode', got: \(rendered)")
        XCTAssertTrue(rendered.contains("Mode solo"), "Expected 'Mode solo', got: \(rendered)")
        XCTAssertTrue(rendered.contains("Mode VS"), "Expected 'Mode VS', got: \(rendered)")
        XCTAssertTrue(rendered.contains("Options"), "Expected 'Options', got: \(rendered)")
        XCTAssertTrue(rendered.contains("Données"), "Expected 'Données', got: \(rendered)")
        for noise in ["Naz", "Oros", "uper", "Smash"] {
            XCTAssertFalse(
                rendered.contains { $0.localizedCaseInsensitiveContains(noise) },
                "Background watermark '\(noise)' must never appear: \(rendered)"
            )
        }
    }

    @MainActor
    func testActRaiserNoisyHUDRejectionPartialDialogueIsolationAndNoInvention() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Corrupted top-right HUD fraction "1e0/0c0 as" / "1e0/0c0" MUST be suppressed while FILLMORE stays intact.
        let hudBox = CGRect(x: 0.65, y: 0.06, width: 0.30, height: 0.05)
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("1e0/0c0 as", overlayBox: hudBox, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isGameplayHUD("1e0/0c0", overlayBox: hudBox, lineCount: 1))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("1e0/0c0 as"))
        XCTAssertTrue(RBTranslationVisionEngine.hasLowercaseDigitCorruption("1e0/0c0"))
        XCTAssertTrue(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("FILLMORE", languageCode: "en"))

        // 2. Multi-segment ActRaiser dialogue box: Sentence 1 clean + Sentence 2 corrupted ("goosencefitten").
        //    Must isolate ONLY Sentence 1 at its exact box (y=0.66..0.75), NEVER inventing a Y-button ending
        //    and NEVER covering Sentence 2 (y=0.77..0.86)!
        let twoSentenceLines: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Press B Button", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.16, y: 0.66, width: 0.42, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "to enter any letter", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.16, y: 0.695, width: 0.56, height: 0.034), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "you select.", confidence: 0.89, screenNormalizedBox: CGRect(x: 0.16, y: 0.728, width: 0.30, height: 0.034), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "press goosencefitten", confidence: 0.82, screenNormalizedBox: CGRect(x: 0.16, y: 0.775, width: 0.56, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "letter entry.", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.16, y: 0.812, width: 0.36, height: 0.034), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedTwo = RBTranslationTextGrouper.group(lines: twoSentenceLines)
        XCTAssertEqual(groupedTwo.count, 1)
        XCTAssertEqual(groupedTwo[0].segments.count, 2)

        let segDiags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: groupedTwo[0].segments.map(\.text),
            languageCode: "en"
        )
        XCTAssertFalse(segDiags[0].hasSevereCorruption)
        XCTAssertTrue(segDiags[1].hasSevereCorruption, "'goosencefitten' must trigger severe corruption without dilution")

        let isolated = RBTranslationPipelineWorker.isolateCleanSegments(
            in: groupedTwo[0],
            segmentDiagnostics: segDiags,
            matchingScreen: .fullScreen
        )
        XCTAssertNotNil(isolated)
        XCTAssertEqual(isolated?.text, "Press B Button to enter any letter you select.")
        XCTAssertLessThan(isolated?.screenNormalizedBox.maxY ?? 1.0, 0.77, "Isolated clean box must NOT cover the corrupted second sentence")

        // 3. Indivisible single-segment corruption ("Press B Button to enter any letter press goosencefitten letter entry."):
        //    cannot be isolated -> MUST return nil and drop the entire block so original text stays legible!
        let fusedSingle = RBGroupedTextBlock(
            id: "s0_b0",
            text: "Press B Button to enter any letter press goosencefitten letter entry.",
            averageConfidence: 0.85,
            screenNormalizedBox: CGRect(x: 0.16, y: 0.66, width: 0.60, height: 0.20),
            overlayNormalizedBox: CGRect(x: 0.16, y: 0.66, width: 0.60, height: 0.20),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 5
        )
        let fusedDiag = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: [fusedSingle.text],
            languageCode: "en"
        )
        XCTAssertTrue(fusedDiag[0].hasSevereCorruption)
        XCTAssertNil(RBTranslationPipelineWorker.isolateCleanSegments(in: fusedSingle, segmentDiagnostics: fusedDiag))
    }

    @MainActor
    func testCounterExamplesDialogueCommonNounsUsefulNumbersProgressiveTextAndUIExclusion() async {
        // 1. Common nouns "link" & "fox" and useful numeric values ("3/5", "500 gold") inside a real
        //    dialogue sentence MUST translate normally even when gameTitle is "Super Smash Bros." (zero global blacklist!).
        let dialogueImg = renderSyntheticDialogueImage(
            lines: [
                "Find the missing link and follow",
                "the quick fox to floor 3/5 for 500 gold.",
            ]
        )
        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("counter_examples.log")),
            outsideRescanIntervalSeconds: 0.5,
            maxMotionWaitSeconds: 0.6,
            gameId: "NALE",
            gameTitle: "Super Smash Bros."
        )
        let res = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: dialogueImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        ) ?? []
        XCTAssertEqual(res.count, 1)
        let out = res[0].translatedText.lowercased()
        XCTAssertTrue(out.contains("link") && out.contains("fox") && out.contains("500"), "Dialogue common nouns and useful numbers must survive, got: \(out)")

        // 2. Scene change immediately replaces stale previous-menu overlay (zero ghosting).
        let menuBImg = renderSyntheticDialogueImage(lines: ["Save your adventure now."])
        let resSceneChange = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: menuBImg, screens: [.fullScreen], capturedAtUptime: 3.0, forceRefresh: false)
        )
        // If text pixel diff dropped stale bubble immediately while awaiting settle, send settled frame.
        let resSettled = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: menuBImg, screens: [.fullScreen], capturedAtUptime: 3.3, forceRefresh: false)
        )
        let finalSceneText = (resSettled ?? resSceneChange)?.first?.translatedText.lowercased() ?? ""
        XCTAssertTrue(finalSceneText.contains("adventure"), "Scene switch must display new screen cleanly, got: \(finalSceneText)")
        XCTAssertFalse(finalSceneText.contains("fox"), "Previous scene text must be completely cleared")

        // 3. `resolveIsolatedRenderView` never captures `RBTranslationOverlayView` or a container hosting it.
        let root = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        let overlay = RBTranslationOverlayView(frame: root.bounds)
        root.addSubview(overlay)
        XCTAssertNil(RBTranslationMetalCapture.resolveIsolatedRenderView(from: overlay))
        XCTAssertNil(RBTranslationMetalCapture.resolveIsolatedRenderView(from: root, excluding: [overlay]))
    }

    @MainActor
    func testPostValidationCacheOrderStalePoisonEvictionAndContextIsolation() async {
        // 1. Translator returning corrupted output must NEVER be displayed OR persisted to cache.
        final class PoisonedTranslator: RBTextTranslating, @unchecked Sendable {
            func translateBatch(_ items: [(id: String, text: String)], sourceLanguage: String?, targetLanguage: String) async throws -> [String: String] {
                var out: [String: String] = [:]
                for item in items {
                    if item.text.lowercased().contains("welcome") {
                        out[item.id] = "Bienvenue héros"
                    } else {
                        out[item.id] = "Score élevé total o00000001000t"
                    }
                }
                return out
            }
            func checkAvailability(sourceLanguage: String?, targetLanguage: String) async -> RBTranslationAvailabilityState { .installed }
            func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {}
            func supportedLanguageCodes() async -> [String] { ["en", "fr"] }
        }

        let dbURL = makeTempURL("hygiene_cache.sqlite3")
        let cache = RBTranslationCache(databaseURL: dbURL, useDiskPersistence: true)

        // Seed valid entry + poisoned legacy entry (as if left behind by an earlier IPA).
        await cache.store(sourceLanguage: "en", targetLanguage: "fr", sourceText: "Welcome hero!", translatedText: "Bienvenue héros !")
        await cache.store(sourceLanguage: "en", targetLanguage: "fr", sourceText: "Open the ancient door now.", translatedText: "Ouvrez la porte o00000001000t")

        // Per-game context isolation keeps "Stock" distinct across games without colliding.
        await cache.store(sourceLanguage: "en", targetLanguage: "fr", sourceText: "Stock", translatedText: "Vies", contextScope: "super_smash_bros|ui")
        await cache.store(sourceLanguage: "en", targetLanguage: "fr", sourceText: "Stock", translatedText: "Réserve", contextScope: "final_fantasy|ui")
        let smashStock = await cache.lookup(sourceLanguage: "en", targetLanguage: "fr", text: "Stock", contextScope: "super_smash_bros|ui")
        let ffStock = await cache.lookup(sourceLanguage: "en", targetLanguage: "fr", text: "Stock", contextScope: "final_fantasy|ui")
        XCTAssertEqual(smashStock, "Vies")
        XCTAssertEqual(ffStock, "Réserve")

        // Trustworthiness gate rejects poisoned outputs and accepts clean outputs.
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "Total High Score o00000001000t", translated: "Score élevé total o00000001000t"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "1e0/0c0 as", translated: "1e0/0c0 comme"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "OPTION Smash P", translated: "OPTION Smash P"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "Mode Se VS uper", translated: "Mode Se VS uper"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: ",Oros", translated: ",Oros"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "press goosencefitten letter", translated: "appuyez sur goosencefitten letter", severeSourceTokens: ["goosencefitten"]))
        XCTAssertTrue(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "Welcome hero!", translated: "Bienvenue héros !"))

        // Pipeline rejects poisoned translator output AND evicts poisoned legacy SQLite entry
        // while preserving the valid "Welcome hero!" cache entry untouched!
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: PoisonedTranslator(),
            cache: cache,
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("poison_order.log"))
        )
        let doorImg = renderSyntheticDialogueImage(lines: ["Open the ancient door now."])
        let doorRes = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: doorImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertTrue(doorRes?.isEmpty ?? true, "Poisoned output must NOT be displayed, got: \(doorRes?.map(\.translatedText) ?? [])")
        let afterEvict = await cache.lookup(sourceLanguage: "en", targetLanguage: "fr", text: "Open the ancient door now.")
        XCTAssertNil(afterEvict, "Poisoned legacy cache entry must be evicted and never re-stored")
        let validStillIntact = await cache.lookup(sourceLanguage: "en", targetLanguage: "fr", text: "Welcome hero!")
        XCTAssertEqual(validStillIntact, "Bienvenue héros !", "Valid user cache entries must NEVER be purged")
    }

    @MainActor
    func testVisualProfileAutoInferenceFor2DAnd3DFramebuffers() {
        // Classic 2D pixel-art consoles infer `.retroPixel2D` automatically from native framebuffer size.
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 256, nativeHeight: 224), .retroPixel2D) // SNES
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 512, nativeHeight: 224), .retroPixel2D) // SNES Hi-Res
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 256, nativeHeight: 240), .retroPixel2D) // NES / PCE
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 240, nativeHeight: 160), .retroPixel2D) // GBA
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 320, nativeHeight: 224), .retroPixel2D) // Mega Drive / Neo Geo
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 256, nativeHeight: 192), .retroPixel2D) // DS single
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 256, nativeHeight: 384), .retroPixel2D) // DS dual stacked

        // 3D / polygonal / textured-UI / HD consoles infer `.textured3D`.
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 320, nativeHeight: 240), .textured3D) // N64 / PS1
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 400, nativeHeight: 240), .textured3D) // 3DS
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 480, nativeHeight: 272), .textured3D) // PSP
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 640, nativeHeight: 480), .textured3D) // GC / PS2
        XCTAssertEqual(RBTranslationVisualProfile.infer(nativeWidth: 1280, nativeHeight: 720), .textured3D) // Switch / PS3
    }

    @MainActor
    func testActRaiserWidePixelDialoguePreservedWithMixedHeightsAndSingleRetroTypo() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Exact measured ActRaiser word geometry (wide pixel spaces 0.036..0.045 + mixed cap/x-height/descender
        //    tight boxes: "I" h=0.034 vs "am" h=0.017) MUST remain intact as ONE single line, never shattered!
        let actRaiserWordSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "I", screenNormalizedBox: CGRect(x: 0.155, y: 0.766, width: 0.020, height: 0.034)),
            .init(text: "am", screenNormalizedBox: CGRect(x: 0.216, y: 0.781, width: 0.052, height: 0.017)),
            .init(text: "the", screenNormalizedBox: CGRect(x: 0.309, y: 0.766, width: 0.075, height: 0.033)),
            .init(text: "Angel", screenNormalizedBox: CGRect(x: 0.420, y: 0.766, width: 0.125, height: 0.036)),
            .init(text: "sent", screenNormalizedBox: CGRect(x: 0.590, y: 0.769, width: 0.098, height: 0.030)),
            .init(text: "to", screenNormalizedBox: CGRect(x: 0.730, y: 0.770, width: 0.048, height: 0.029)),
        ]
        for profile in [RBTranslationVisualProfile.retroPixel2D, RBTranslationVisualProfile.textured3D] {
            let lines = RBTranslationVisionEngine.splitWordSamplesIntoLines(
                actRaiserWordSamples,
                confidence: 0.90,
                screenIndex: 0,
                screenOutputRect: full,
                visualProfile: profile
            )
            XCTAssertEqual(lines.map(\.text), ["I am the Angel sent to"], "Wide retro pixel line must stay intact in profile \(profile)")
        }

        // 2. Lowercase prose words across multiple dialogue rows must NEVER be misclassified as a character portrait grid.
        let fragmentedProse: [RBRecognizedLine] = [
            RBRecognizedLine(text: "you", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.25, y: 0.70, width: 0.07, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "am", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.20, y: 0.78, width: 0.06, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "the", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.32, y: 0.78, width: 0.07, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "sent", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.50, y: 0.78, width: 0.08, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "help", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.16, y: 0.85, width: 0.08, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "recover", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.32, y: 0.85, width: 0.13, height: 0.024), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "your", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.50, y: 0.85, width: 0.08, height: 0.024), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedProse = RBTranslationTextGrouper.group(lines: fragmentedProse)
        XCTAssertFalse(groupedProse.isEmpty, "Lowercase dialogue prose must never be suppressed as a portrait grid")

        // 3. Single 1-letter pixel-font typo inside a clean multi-word retro dialogue ("recorer" / "strensth")
        //    must NOT hard-kill the dialogue, while multiple long typos ("recorer ... prosress") or unrecoverable
        //    fused gibberish ("goosencefitten") STILL trigger `hasSevereCorruption = true`!
        let diags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: [
                "I am the Angel sent to help you recorer your lost strength.",
                "I am the Angel sent to help you recover your lost strensth.",
                "Would you like to recorer the prosress your world has made?",
                "press goosencefitten letter entry.",
            ],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertFalse(diags[0].hasSevereCorruption, "Single 1-char typo 'recorer' in long clean retro sentence must not hard-delete dialogue")
        XCTAssertFalse(diags[1].hasSevereCorruption, "Single 1-char typo 'strensth' in long clean retro sentence must not hard-delete dialogue")
        XCTAssertTrue(diags[2].hasSevereCorruption, "Two long typos ('recorer' + 'prosress') must still fail severe gate")
        XCTAssertTrue(diags[3].hasSevereCorruption, "Unrecoverable fused gibberish ('goosencefitten') must still fail severe gate")

        // 4. End-to-end real Apple Vision OCR on ActRaiser's 5-line black-box dialogue with top HUD intact!
        let size = CGSize(width: 768, height: 672)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let actRaiserImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor(red: 0.20, green: 0.32, blue: 0.65, alpha: 1.0).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // Top HUD bar (FILLMORE + SP 020/020) — must stay untouched.
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 74))
            let hudAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("FILLMORE" as NSString).draw(at: CGPoint(x: 120, y: 12), withAttributes: hudAttrs)
            ("SP 020/020" as NSString).draw(at: CGPoint(x: 540, y: 36), withAttributes: hudAttrs)

            // Bottom dialogue box with crisp white monospace retro text.
            UIColor.black.setFill()
            ctx.fill(CGRect(x: 72, y: 446, width: 624, height: 196))
            let dlgAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 25, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let lines = [
                "Are you awake?",
                "Sir COO",
                "I am the Angel sent to",
                "help you recover your",
                "lost strength.",
            ]
            for (idx, line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: 112, y: 462 + CGFloat(idx) * 34), withAttributes: dlgAttrs)
            }
        }.cgImage!

        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: MockGameTranslator(prefix: "[FR] "),
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("actraiser_5line.log")),
            gameId: "ACTRAISER",
            gameTitle: "ActRaiser"
        )
        let out = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: actRaiserImg,
                screens: [.fullScreen],
                capturedAtUptime: 1.0,
                forceRefresh: true,
                visualProfile: .retroPixel2D
            )
        ) ?? []
        let combined = out.map(\.translatedText).joined(separator: "\n")
        XCTAssertFalse(out.isEmpty, "ActRaiser 5-line dialogue MUST produce a translation")
        XCTAssertTrue(combined.contains("Are you awake?"), "Expected first line translated, got: \(combined)")
        XCTAssertTrue(combined.contains("Angel") && combined.contains("strength"), "Expected full dialogue translated, got: \(combined)")
        XCTAssertFalse(combined.contains("FILLMORE") || combined.contains("020/020"), "Top HUD must remain untouched: \(combined)")
    }

    @MainActor
    func testSmashBros1PGameModeStaticStaggeredSlideInDarkTextOnLavenderPillsAndBonus2() async {
        // 1. Tightly kerned game numbering ("Bonus2", "Stage1", "World3", "Level12") must NOT trigger
        //    `hasLowercaseDigitCorruption`, while real OCR corruptions ("y00", "0ne", "1e0/0c0", "o00000001000t",
        //    "wi11", "sav0") remain strictly rejected!
        for valid in ["Bonus1", "Bonus2", "Stage1", "World3", "Level12", "Player1"] {
            XCTAssertFalse(RBTranslationVisionEngine.hasLowercaseDigitCorruption(valid), "'\(valid)' must be accepted")
        }
        for corrupt in ["y00", "0ne", "1et", "1e0/0c0", "o00000001000t", "wi11", "sav0"] {
            XCTAssertTrue(RBTranslationVisionEngine.hasLowercaseDigitCorruption(corrupt), "'\(corrupt)' must be rejected")
        }
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("Bonus2 Practice"), "Bonus 2 Practice")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("PS2"), "PS2")
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("Lv12"), "Lv12")

        // 2. End-to-end real Apple Vision test reproducing Smash Bros `1P Game Mode`:
        //    - t=1.0: `1P Game` (black text on bright red pill) lands first and locks as `Mode solo`.
        //    - t=1.45 (within 0.75s outside cooldown): `Training Mode`, `Bonus 1 Practice`, `Bonus2 Practice`
        //      (BLACK text on MEDIUM LAVENDER pills RGB(120,125,175)) finish sliding in -> throttled (`nil`).
        //    - t=1.90 (100% STATIC screen — zero pixel change since t=1.45!): pending outside rescan fires and
        //      translates ALL 4 buttons while keeping dim background `SMASH` watermark suppressed!
        func renderSmash1PSubmenu(showLowerPills: Bool) -> CGImage {
            let size = CGSize(width: 800, height: 600)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // Dim grey background watermark (must stay suppressed).
                let wmAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 44, weight: .black),
                    .foregroundColor: UIColor(white: 0.22, alpha: 1.0),
                ]
                ("SMASH" as NSString).draw(at: CGPoint(x: 40, y: 260), withAttributes: wmAttrs)

                // Top red pill with crisp black text ("1P Game").
                UIColor(red: 0.96, green: 0.06, blue: 0.20, alpha: 1.0).setFill()
                UIBezierPath(roundedRect: CGRect(x: 380, y: 90, width: 340, height: 66), cornerRadius: 33).fill()
                let redPillAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 38, weight: .heavy),
                    .foregroundColor: UIColor.black,
                ]
                ("1P Game" as NSString).draw(at: CGPoint(x: 465, y: 100), withAttributes: redPillAttrs)

                if showLowerPills {
                    let lavender = UIColor(red: 120.0 / 255.0, green: 125.0 / 255.0, blue: 175.0 / 255.0, alpha: 1.0)
                    let lavPillAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 34, weight: .heavy),
                        .foregroundColor: UIColor.black,
                    ]
                    let lavSmallAttrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 30, weight: .heavy),
                        .foregroundColor: UIColor.black,
                    ]

                    lavender.setFill()
                    UIBezierPath(roundedRect: CGRect(x: 330, y: 215, width: 350, height: 62), cornerRadius: 31).fill()
                    ("Training Mode" as NSString).draw(at: CGPoint(x: 375, y: 224), withAttributes: lavPillAttrs)

                    lavender.setFill()
                    UIBezierPath(roundedRect: CGRect(x: 280, y: 318, width: 360, height: 54), cornerRadius: 27).fill()
                    ("Bonus 1 Practice" as NSString).draw(at: CGPoint(x: 330, y: 326), withAttributes: lavSmallAttrs)

                    lavender.setFill()
                    UIBezierPath(roundedRect: CGRect(x: 255, y: 392, width: 360, height: 54), cornerRadius: 27).fill()
                    ("Bonus2 Practice" as NSString).draw(at: CGPoint(x: 305, y: 400), withAttributes: lavSmallAttrs)
                }
            }.cgImage!
        }

        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: MockGameTranslator(prefix: "[FR] "),
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("smash_1p_submenu.log")),
            outsideRescanIntervalSeconds: 0.75,
            maxMotionWaitSeconds: 0.80,
            gameId: "NALE",
            gameTitle: "Super Smash Bros."
        )

        let fullMenuImg = renderSmash1PSubmenu(showLowerPills: true)
        // t=1.0: Only `1P Game` has landed -> translates to `Mode solo` and locks.
        let r1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderSmash1PSubmenu(showLowerPills: false), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        ) ?? []
        XCTAssertEqual(r1.map(\.translatedText), ["Mode solo"])

        // t=1.45: All 3 lavender buttons land inside the 0.75s cooldown -> throttled (`nil`), but pending flag MUST be set!
        let r2 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: fullMenuImg, screens: [.fullScreen], capturedAtUptime: 1.45, forceRefresh: false)
        )
        XCTAssertNil(r2, "Outside scan during 0.75s cooldown should still be throttled")

        // t=1.90: Exact same STATIC image (`eval.changed == false`) after cooldown elapsed -> MUST scan & translate all 3 new buttons!
        let r3 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: fullMenuImg, screens: [.fullScreen], capturedAtUptime: 1.90, forceRefresh: false)
        ) ?? []
        let texts3 = r3.map(\.translatedText)
        XCTAssertTrue(texts3.contains("Mode solo"), "1P Game must remain translated: \(texts3)")
        XCTAssertTrue(texts3.contains { $0.contains("Training Mode") }, "Training Mode on lavender pill MUST translate: \(texts3)")
        XCTAssertTrue(texts3.contains { $0.contains("Bonus 1 Practice") }, "Bonus 1 Practice on lavender pill MUST translate: \(texts3)")
        XCTAssertTrue(texts3.contains { $0.contains("Bonus 2 Practice") || $0.contains("Bonus2 Practice") }, "Bonus2 Practice on lavender pill MUST translate: \(texts3)")
        XCTAssertFalse(texts3.contains { $0.localizedCaseInsensitiveContains("SMASH") }, "Dim SMASH watermark must stay suppressed: \(texts3)")
    }

    @MainActor
    func testTypewriterDialogueWaitsUntilCompleteAndTranslatesOnceDespiteScrollingSkyAndBlinkingArrow() async {
        func renderActRaiserTypewriterScene(
            skyOffset: CGFloat,
            lines: [String],
            showDialogueBox: Bool,
            showBlinkArrow: Bool
        ) -> CGImage {
            let size = CGSize(width: 768, height: 672)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                // Animated sky + scrolling clouds in upper 60% of frame.
                UIColor(red: 0.22, green: 0.36, blue: 0.78, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor(white: 0.92, alpha: 1.0).setFill()
                for i in 0..<5 {
                    let x = (CGFloat(i) * 185.0 + skyOffset).truncatingRemainder(dividingBy: size.width)
                    ctx.fill(CGRect(x: x, y: 120 + CGFloat(i % 2) * 85, width: 120, height: 48))
                }
                if showDialogueBox {
                    UIColor.black.setFill()
                    ctx.fill(CGRect(x: 72, y: 440, width: 624, height: 210))
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .bold),
                        .foregroundColor: UIColor.white,
                    ]
                    for (idx, line) in lines.enumerated() {
                        (line as NSString).draw(at: CGPoint(x: 108, y: 454 + CGFloat(idx) * 32), withAttributes: attrs)
                    }
                    if showBlinkArrow {
                        UIColor.white.setFill()
                        ctx.fill(CGRect(x: 376, y: 626, width: 16, height: 12))
                    }
                }
            }.cgImage!
        }

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("typewriter_once.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        // Production defaults (`maxMotionWaitSeconds = 3.60`, `requiredSettleQuietSeconds = 0.38`).
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.75,
            maxMotionWaitSeconds: 3.60,
            gameId: "ACTRAISER",
            gameTitle: "ActRaiser"
        )

        // Scenario A: Empty sky -> Brand-new 5-line typewriter dialogue taking 1.6s to print
        // (longer than the old 1.15s timeout!) MUST NOT translate mid-scroll!
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderActRaiserTypewriterScene(skyOffset: 0, lines: [], showDialogueBox: false, showBlinkArrow: false),
                screens: [.fullScreen],
                capturedAtUptime: 1.0,
                forceRefresh: true,
                visualProfile: .retroPixel2D
            )
        )
        XCTAssertEqual(mockTranslator.batchCalls, 0)

        let progressiveSteps: [(Double, [String])] = [
            (2.0, ["Are you awake?"]),
            (2.4, ["Are you awake?", "Sir COO"]),
            (2.8, ["Are you awake?", "Sir COO", "I am the Angel sent to"]),
            (3.2, ["Are you awake?", "Sir COO", "I am the Angel sent to", "help you recover your"]),
            (3.6, ["Are you awake?", "Sir COO", "I am the Angel sent to", "help you recover your", "lost strength."]),
        ]
        for (idx, step) in progressiveSteps.enumerated() {
            let midRes = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderActRaiserTypewriterScene(skyOffset: CGFloat((idx + 1) * 40), lines: step.1, showDialogueBox: true, showBlinkArrow: false),
                    screens: [.fullScreen],
                    capturedAtUptime: step.0,
                    forceRefresh: false,
                    visualProfile: .retroPixel2D
                )
            )
            XCTAssertNil(midRes, "Must not translate mid-typewriter at t=\(step.0)")
            XCTAssertEqual(mockTranslator.batchCalls, 0, "Zero translator calls allowed while typewriter is still printing at t=\(step.0)")
        }

        let completeLines = progressiveSteps.last!.1
        // t=3.80 (first quiet tick: dt = 0.20s < 0.38s) -> still confirming text truly stopped printing.
        let confirm1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderActRaiserTypewriterScene(skyOffset: 240, lines: completeLines, showDialogueBox: true, showBlinkArrow: false),
                screens: [.fullScreen],
                capturedAtUptime: 3.80,
                forceRefresh: false,
                visualProfile: .retroPixel2D
            )
        )
        XCTAssertNil(confirm1, "First 200ms quiet tick after active typing should hold briefly to confirm completion")
        XCTAssertEqual(mockTranslator.batchCalls, 0)

        // t=4.05 (second quiet tick: dt = 0.45s >= 0.38s, WITH blinking arrow turning ON!) -> settles & translates ONCE!
        let settled = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderActRaiserTypewriterScene(skyOffset: 290, lines: completeLines, showDialogueBox: true, showBlinkArrow: true),
                screens: [.fullScreen],
                capturedAtUptime: 4.05,
                forceRefresh: false,
                visualProfile: .retroPixel2D
            )
        ) ?? []
        XCTAssertEqual(settled.count, 1, "Complete settled dialogue must emit 1 unified block")
        XCTAssertEqual(mockTranslator.batchCalls, 1, "Complete dialogue must translate in a single batch")
        let settledText = settled.first?.translatedText ?? ""
        XCTAssertTrue(settledText.contains("Are you awake?") && settledText.contains("strength"), "Must contain complete dialogue, got: \(settledText)")

        // Scenario B: Static finished dialogue for 7 more seconds with continuously moving clouds AND
        // blinking `▼` arrow toggling ON/OFF every frame -> ZERO re-translations, bounded OCR passes!
        let ocrPassesBeforeStatic = metrics.snapshot().ocrPasses
        for tick in 1...12 {
            let t = 4.05 + Double(tick) * 0.55
            let resStatic = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderActRaiserTypewriterScene(
                        skyOffset: CGFloat(300 + tick * 55),
                        lines: completeLines,
                        showDialogueBox: true,
                        showBlinkArrow: (tick % 2 == 0)
                    ),
                    screens: [.fullScreen],
                    capturedAtUptime: t,
                    forceRefresh: false,
                    visualProfile: .retroPixel2D
                )
            )
            if let blocks = resStatic {
                XCTAssertEqual(blocks.first?.translatedText, settledText, "Static dialogue translation must never drift or re-translate at tick \(tick)")
            }
            XCTAssertEqual(mockTranslator.batchCalls, 1, "Static finished dialogue must NEVER trigger a second translation (tick \(tick))")
        }
        let ocrPassesDuringStatic = metrics.snapshot().ocrPasses - ocrPassesBeforeStatic
        XCTAssertLessThanOrEqual(ocrPassesDuringStatic, 4, "Outside-scan backoff must prevent per-second full-screen OCR over moving clouds, got \(ocrPassesDuringStatic)")
    }

    @MainActor
    func testStabilizerReplaceProvisionalRefusesDegradedFollowupAndBottomRightBlinkIgnored() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Bottom-right blinking `▼` cursor inside a dialogue box must be ignored by `hasROIChanged`.
        let det = RBTranslationChangeDetector()
        func renderBottomRightArrow(showArrow: Bool) -> CGImage {
            let size = CGSize(width: 320, height: 240)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 16, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                ("Press B Button to continue." as NSString).draw(at: CGPoint(x: 32, y: 168), withAttributes: attrs)
                if showArrow {
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: 278, y: 212, width: 10, height: 10))
                }
            }.cgImage!
        }
        let sigOff = det.signature(from: renderBottomRightArrow(showArrow: false))!
        let sigOn = det.signature(from: renderBottomRightArrow(showArrow: true))!
        let box = CGRect(x: 0.08, y: 0.68, width: 0.84, height: 0.26)
        let roiDelta = RBTranslationChangeDetector.measureROIChange(previous: sigOff, current: sigOn, normalizedBox: box)
        XCTAssertTrue(roiDelta.isIsolatedBottomIndicatorBlink, "Bottom-right blinking indicator must be recognized")
        XCTAssertFalse(RBTranslationChangeDetector.hasROIChanged(previous: sigOff, current: sigOn, normalizedBox: box))

        // 2. `replaceProvisional: true` replaces a partial provisional read with a fuller settled read,
        //    but NEVER lets a shorter degraded follow-up destroy a complete clean translation!
        var stabilizer = RBTranslationStabilizer()
        let fullClean = RBTranslatedTextBlock(
            stableID: "d1",
            sourceText: "Press B Button to enter any letter you select. Press Y Button to cancel any letter entry.",
            translatedText: "Appuyez sur le bouton B pour saisir une lettre. Appuyez sur le bouton Y pour annuler.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.66, width: 0.72, height: 0.24),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 6,
            fromCache: false,
            confidence: 0.90,
            qualityScore: 0.90
        )
        _ = stabilizer.update(with: [fullClean])

        let degradedShort = RBTranslatedTextBlock(
            stableID: "d2",
            sourceText: "Press B Button to enter any letter entry.",
            translatedText: "Appuyez sur le bouton B pour entrer n'importe quelle entrée de lettre.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.66, width: 0.72, height: 0.18),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 3,
            fromCache: false,
            confidence: 0.80,
            qualityScore: 0.74
        )
        let afterDegraded = stabilizer.update(with: [degradedShort], replaceProvisional: true)
        XCTAssertEqual(afterDegraded.first?.translatedText, fullClean.translatedText, "Degraded shorter follow-up must NEVER overwrite a complete clean translation")
    }

    func testScrolledDialogueReplacesCarryOverPageAndRefusesTruncatedSubsetOverwrite() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Stabilizer: scrolled RPG page sharing 3-4 carry-over lines must STILL replace old page,
        //    whereas a truncated subset of the SAME settled 6-line dialogue must NEVER overwrite it.
        var stabilizer = RBTranslationStabilizer()
        let fullPage = RBTranslatedTextBlock(
            stableID: "s1",
            sourceText: "rest? With each new day we must renew our effort to create a peaceful world for our people and their Master.",
            translatedText: "Repos ? À chaque nouveau jour, nous devons renouveler nos efforts pour créer un monde pacifique pour notre peuple et leur Maître.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.66, width: 0.72, height: 0.24),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 6,
            fromCache: false,
            confidence: 0.92,
            qualityScore: 0.92
        )
        _ = stabilizer.update(with: [fullPage])

        let truncatedFragment = RBTranslatedTextBlock(
            stableID: "s2",
            sourceText: "effort to create a peaceful world for our people and their Master.",
            translatedText: "Effort de notre peuple et de leur Maître.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.72, height: 0.16),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 3,
            fromCache: false,
            confidence: 0.85,
            qualityScore: 0.80
        )
        let afterTruncated = stabilizer.update(with: [truncatedFragment])
        XCTAssertEqual(afterTruncated.first?.translatedText, fullPage.translatedText, "Truncated tail subset must NEVER overwrite complete settled dialogue")

        // Now advance/scroll the RPG dialogue upward: first lines carry over, bottom adds new text.
        XCTAssertTrue(
            RBTranslationStabilizer.isScrolledOrDifferentDialogue(
                previous: "I am the Angel sent to help you recover your lost strength.",
                candidate: "help you recover your lost strength. Now, all types of monsters rule the earth."
            )
        )
        let scrolledNext = RBTranslatedTextBlock(
            stableID: "s3",
            sourceText: "peaceful world for our people and their Master. This all came about because of Tanzra.",
            translatedText: "Monde pacifique pour notre peuple et leur Maître. Tout cela est arrivé à cause de Tanzra.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.66, width: 0.72, height: 0.24),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 6,
            fromCache: false,
            confidence: 0.90,
            qualityScore: 0.88
        )
        let afterScroll = stabilizer.update(with: [scrolledNext])
        XCTAssertEqual(afterScroll.first?.translatedText, scrolledNext.translatedText, "Scrolled dialogue carrying over top lines MUST replace the previous page")

        // 2. End-to-end worker test: scrolling from Page 1 to Page 2 with carry-over lines must translate Page 2.
        func renderDialoguePage(lines: [String]) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.10, green: 0.18, blue: 0.48, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 40, y: 196, width: 560, height: 140))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                var y: CGFloat = 206
                for line in lines {
                    (line as NSString).draw(at: CGPoint(x: 56, y: y), withAttributes: attrs)
                    y += 30
                }
            }.cgImage!
        }

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("scroll_carryover.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.3,
            maxMotionWaitSeconds: 0.6
        )

        let page1Img = renderDialoguePage(lines: [
            "I am the Angel sent to",
            "help you recover your",
            "lost strength.",
        ])
        let res1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: page1Img, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        )
        XCTAssertTrue(res1?.first?.translatedText.contains("Angel") ?? false)

        let page2Img = renderDialoguePage(lines: [
            "help you recover your",
            "lost strength. Now all",
            "monsters rule the earth.",
        ])
        let p2a = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: page2Img, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        let p2b = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: page2Img, screens: [.fullScreen], capturedAtUptime: 2.25, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        let page2Blocks = p2b ?? p2a
        let page2Out = page2Blocks?.first?.translatedText.lowercased() ?? ""
        XCTAssertTrue(
            page2Out.contains("monsters") && page2Out.contains("earth"),
            "Scrolled page retaining top carry-over lines must translate new bottom dialogue, got: \(page2Out)"
        )
    }

    @MainActor
    func testRetroPixelCandidateDisambiguationForJowNowAndButtonPunctuation() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Spell diagnostics must flag "JOW." inside mixed-case prose while preserving "START", "HP", "Sir COO", and "NOW".
        let diags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: [
                "JOW. all types of monsters are in total control.",
                "Press START Button to continue.",
                "Press ! Button to cancel.",
                "Sir COO recovered 20 HP.",
                "NOW YOU CAN SAVE THE WORLD.",
            ],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertEqual(diags[0].misspelledWords, 1, "JOW. inside mixed-case English prose must be flagged")
        XCTAssertEqual(diags[1].misspelledWords, 0, "START in button instruction must stay valid")
        XCTAssertEqual(diags[2].misspelledWords, 1, "! in button slot must be flagged as misspelled")
        XCTAssertEqual(diags[3].misspelledWords, 0, "Honorific + all-caps name (Sir COO) and HP must stay valid")
        XCTAssertEqual(diags[4].misspelledWords, 0, "ALL-CAPS NOW banner must stay valid")

        // 2. Top-candidate disambiguation must recover "Now, all types of" over "JOW. all types of"
        //    and "Press Y Button" over "Press ! Button" with zero extra OCR passes.
        let lineJow = RBRecognizedLine(
            text: "JOW. all types of",
            confidence: 0.88,
            screenNormalizedBox: CGRect(x: 0.16, y: 0.72, width: 0.45, height: 0.04),
            screenIndex: 0,
            screenOutputRect: full,
            alternativeTexts: ["Now, all types of", "HOW. all types of"]
        )
        let lineBang = RBRecognizedLine(
            text: "Press ! Button",
            confidence: 0.86,
            screenNormalizedBox: CGRect(x: 0.16, y: 0.78, width: 0.35, height: 0.04),
            screenIndex: 0,
            screenOutputRect: full,
            alternativeTexts: ["Press Y Button"]
        )
        let resolved = RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
            [lineJow, lineBang],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertEqual(resolved[0].text, "Now, all types of")
        XCTAssertEqual(resolved[1].text, "Press Y Button")
    }

    @MainActor
    func testTightMultiLineBoxNoCrossLineWordStealingAndTopLeftGaugeHUD() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Tightly stacked 6-line dialogue: right-edge word on row 2 ("letter") or row 4 ("START")
        //    must NEVER bleed onto row 1 ("Press Y Button") or row 3 ("entry.")!
        let samples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "Press", screenNormalizedBox: CGRect(x: 0.16, y: 0.700, width: 0.09, height: 0.032)),
            .init(text: "Y", screenNormalizedBox: CGRect(x: 0.26, y: 0.700, width: 0.02, height: 0.032)),
            .init(text: "Button", screenNormalizedBox: CGRect(x: 0.29, y: 0.700, width: 0.11, height: 0.032)),
            .init(text: "to", screenNormalizedBox: CGRect(x: 0.16, y: 0.734, width: 0.04, height: 0.032)),
            .init(text: "cancel", screenNormalizedBox: CGRect(x: 0.21, y: 0.734, width: 0.11, height: 0.032)),
            .init(text: "any", screenNormalizedBox: CGRect(x: 0.33, y: 0.734, width: 0.06, height: 0.032)),
            .init(text: "letter", screenNormalizedBox: CGRect(x: 0.42, y: 0.728, width: 0.10, height: 0.032)),
            .init(text: "entry.", screenNormalizedBox: CGRect(x: 0.16, y: 0.768, width: 0.10, height: 0.032)),
            .init(text: "START", screenNormalizedBox: CGRect(x: 0.28, y: 0.794, width: 0.10, height: 0.032)),
        ]
        let split = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            samples,
            confidence: 0.90,
            screenIndex: 0,
            screenOutputRect: full,
            visualProfile: .retroPixel2D
        )
        XCTAssertFalse(split.contains { $0.text.contains("Buttonletter") || $0.text.contains("Button letter") })
        XCTAssertFalse(split.contains { $0.text.contains("entry. START") })

        // Verify grouper keeps "Press Y Button" separate from "to cancel any letter" along same visual row checks.
        let tightLines = [
            RBRecognizedLine(text: "Press Y Button", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.700, width: 0.24, height: 0.030), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "letter", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.43, y: 0.730, width: 0.10, height: 0.030), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedTight = RBTranslationTextGrouper.group(lines: tightLines)
        XCTAssertFalse(groupedTight.first?.text.contains("Buttonletter") ?? true)
        XCTAssertFalse(groupedTight.first?.text.contains("Press Y Button letter") ?? true)

        // 2. Top-left HUD gauge misread ("ANGEL mimi") must be rejected as HUD,
        //    while genuine menu titles ("Mini Game", "World Map") remain intact.
        XCTAssertTrue(
            RBTranslationTextGrouper.isGameplayHUD(
                "ANGEL mimi",
                overlayBox: CGRect(x: 0.02, y: 0.05, width: 0.26, height: 0.05),
                lineCount: 1,
                averageConfidence: 0.85
            )
        )
        XCTAssertFalse(
            RBTranslationTextGrouper.isGameplayHUD(
                "Mini Game",
                overlayBox: CGRect(x: 0.35, y: 0.12, width: 0.22, height: 0.05),
                lineCount: 1,
                averageConfidence: 0.92
            )
        )
        XCTAssertFalse(
            RBTranslationTextGrouper.isGameplayHUD(
                "World Map",
                overlayBox: CGRect(x: 0.35, y: 0.08, width: 0.22, height: 0.05),
                lineCount: 1,
                averageConfidence: 0.92
            )
        )
    }

    @MainActor
    func testSmash3DModeSelectWatermarkCleanupAndCharacterSelectColonSplitAndBackButton() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Background watermark fragments ("Naz", "Super-", ", Oros") + "VS MODE Super" collision
        //    must be stripped/separated so ONLY real UI commands remain and translate cleanly!
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish(", Oros"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("Super-"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: ", Oros", translated: ", Oros"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "Super-", translated: "Super-"))

        let grouperLines = [
            RBRecognizedLine(text: "Naz", confidence: 0.72, screenNormalizedBox: CGRect(x: 0.69, y: 0.05, width: 0.09, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "1P MODE", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.72, y: 0.18, width: 0.18, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "VS MODE", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.57, y: 0.32, width: 0.18, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Super-", confidence: 0.68, screenNormalizedBox: CGRect(x: 0.78, y: 0.32, width: 0.12, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: ", Oros", confidence: 0.66, screenNormalizedBox: CGRect(x: 0.80, y: 0.40, width: 0.10, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "OPTION", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.53, y: 0.48, width: 0.16, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "DATA", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.43, y: 0.65, width: 0.13, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedSmash = RBTranslationTextGrouper.group(lines: grouperLines)
        XCTAssertFalse(groupedSmash.contains { $0.text.contains("Oros") || $0.text.contains("Super-") })
        XCTAssertTrue(groupedSmash.contains { $0.text == "VS MODE" })

        // Verify worker refuses to resurrect "Naz" via vertical menu alignment alongside "Mode solo".
        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("smash_noise.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.5,
            maxMotionWaitSeconds: 5.5
        )
        // Render "Naz" (background noise at same X above "1P MODE") vs real "1P MODE"
        let size = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let menuImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("Naz" as NSString).draw(at: CGPoint(x: 420, y: 40), withAttributes: attrs)
            ("1P MODE" as NSString).draw(at: CGPoint(x: 420, y: 95), withAttributes: attrs)
            ("OPTION" as NSString).draw(at: CGPoint(x: 340, y: 185), withAttributes: attrs)
            ("DATA" as NSString).draw(at: CGPoint(x: 280, y: 245), withAttributes: attrs)
        }.cgImage!
        let blocks = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: menuImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .textured3D)
        ) ?? []
        XCTAssertFalse(blocks.contains { $0.translatedText.localizedCaseInsensitiveContains("naz") }, "Unclean unchanged fragment 'Naz' must never ride vertical menu alignment")
        XCTAssertTrue(blocks.contains { $0.translatedText == "Mode solo" })
        XCTAssertTrue(blocks.contains { $0.translatedText == "Options" })
        XCTAssertTrue(blocks.contains { $0.translatedText == "Données" })

        // 2. Colon-split on Character Select ("LEVEL : EASY" -> "LEVEL :" + "EASY", "STOCK : <" -> "STOCK :")
        let levelSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "LEVEL", screenNormalizedBox: CGRect(x: 0.54, y: 0.64, width: 0.09, height: 0.04)),
            .init(text: ":", screenNormalizedBox: CGRect(x: 0.635, y: 0.64, width: 0.012, height: 0.04)),
            .init(text: "EASY", screenNormalizedBox: CGRect(x: 0.70, y: 0.64, width: 0.08, height: 0.04)),
        ]
        let splitLevel = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            levelSamples,
            confidence: 0.92,
            screenIndex: 0,
            screenOutputRect: full,
            visualProfile: .textured3D
        )
        XCTAssertEqual(splitLevel.map(\.text), ["LEVEL :", "EASY"])

        let stockSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "STOCK", screenNormalizedBox: CGRect(x: 0.54, y: 0.72, width: 0.09, height: 0.04)),
            .init(text: ":", screenNormalizedBox: CGRect(x: 0.635, y: 0.72, width: 0.012, height: 0.04)),
            .init(text: "<", screenNormalizedBox: CGRect(x: 0.69, y: 0.72, width: 0.03, height: 0.04)),
        ]
        let splitStock = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            stockSamples,
            confidence: 0.88,
            screenIndex: 0,
            screenOutputRect: full,
            visualProfile: .textured3D
        )
        XCTAssertEqual(splitStock.map(\.text), ["STOCK :"])
        XCTAssertEqual(
            RBTranslationGlossary.lookupContextualUI(
                text: "STOCK :",
                sourceLanguage: "en",
                targetLanguage: "fr",
                context: RBTranslationGlossary.Context(
                    isMenuOrShortLabel: true,
                    screenSiblingTexts: ["LEVEL :", "EASY", "BACK"]
                )
            ),
            "Vies"
        )

        // 3. Top-bar nav arrow stripping ("44BACK", "4 4 BACK", "II BACK" -> "BACK")
        let navRaw = [
            RBRecognizedLine(text: "44BACK", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.78, y: 0.08, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "4 4 BACK", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.78, y: 0.15, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "II BACK", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.50, y: 0.08, width: 0.14, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedNav = RBTranslationTextGrouper.group(lines: navRaw)
        XCTAssertEqual(groupedNav.count, 3)
        XCTAssertTrue(groupedNav.allSatisfy { $0.text == "BACK" })

        // 4. Compact single-line menu transitions must cap settle wait at <= 0.70s (never blanking 3.6-5.5s).
        func renderDifficultyRow(valueText: String, showDot: Bool) -> CGImage {
            UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor.black.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                ("Level" as NSString).draw(at: CGPoint(x: 64, y: 180), withAttributes: attrs)
                (valueText as NSString).draw(at: CGPoint(x: 340, y: 180), withAttributes: attrs)
                if showDot {
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: 408, y: 192, width: 12, height: 12))
                }
            }.cgImage!
        }
        let compactWorker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("compact_settle.log")),
            outsideRescanIntervalSeconds: 0.4,
            maxMotionWaitSeconds: 5.5
        )
        let compact1 = renderDifficultyRow(valueText: "Easy", showDot: false)
        _ = await compactWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: compact1, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .textured3D)
        )
        let compact2 = renderDifficultyRow(valueText: "Hard", showDot: false)
        _ = await compactWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: compact2, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .textured3D)
        )
        let compact2Pulse = renderDifficultyRow(valueText: "Hard", showDot: true)
        let duringCap = await compactWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: compact2Pulse, screens: [.fullScreen], capturedAtUptime: 2.35, forceRefresh: false, visualProfile: .textured3D)
        )
        XCTAssertNil(duringCap, "Brief motion inside 0.70s compact menu settle window stays debounced")
        let afterCompactCap = await compactWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: compact2, screens: [.fullScreen], capturedAtUptime: 2.85, forceRefresh: false, visualProfile: .textured3D)
        )
        XCTAssertTrue(
            afterCompactCap?.contains(where: { $0.translatedText.localizedCaseInsensitiveContains("hard") }) ?? false,
            "Compact single-line menu must complete settle by <= 0.70s even with adjacent UI pulse, got: \(String(describing: afterCompactCap?.map(\.translatedText)))"
        )
    }

    @MainActor
    func testTopRPGDialogueOverMovingCloudsSettlesFastWithoutStallingAndClearsStaleBubble() async {
        // 1. FF4-style top navy dialogue box above scrolling white clouds must confine its watch ROI
        //    to the dark box and NEVER bleed downward into moving clouds (eliminating the 4-6s settle stall).
        func renderTopDialogueOverClouds(skyOffset: CGFloat, lines: [String], showBox: Bool) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.14, green: 0.44, blue: 0.88, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor(white: 0.96, alpha: 1.0).setFill()
                for i in 0..<6 {
                    let x = (CGFloat(i) * 150.0 + skyOffset).truncatingRemainder(dividingBy: size.width)
                    ctx.fill(CGRect(x: x, y: 150 + CGFloat(i % 2) * 70, width: 110, height: 42))
                }
                if showBox {
                    UIColor(red: 0.0, green: 0.0, blue: 0.25, alpha: 1.0).setFill()
                    ctx.fill(CGRect(x: 24, y: 12, width: 592, height: 92))
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: 20, weight: .bold),
                        .foregroundColor: UIColor.white,
                    ]
                    for (idx, line) in lines.enumerated() {
                        (line as NSString).draw(at: CGPoint(x: 42, y: 20 + CGFloat(idx) * 26), withAttributes: attrs)
                    }
                }
            }.cgImage!
        }

        let detector = RBTranslationChangeDetector()
        let imgEmpty = renderTopDialogueOverClouds(skyOffset: 0, lines: [], showBox: false)
        let imgBox = renderTopDialogueOverClouds(skyOffset: 60, lines: ["Crew: Captain, we will", "arrive at Baron shortly."], showBox: true)
        let sigEmpty = detector.signature(from: imgEmpty)!
        let sigBox = detector.signature(from: imgBox)!
        let textRegion = RBTranslationChangeDetector.changedHighContrastTextRegion(previous: sigEmpty, current: sigBox)!
        let boundedPanel = RBTranslationChangeDetector.expandDarkDialoguePanelBounds(in: sigBox, from: textRegion, maxExtraHeight: 0.22)
        XCTAssertLessThanOrEqual(boundedPanel.maxY, 0.36, "Watch ROI must stay inside the top dark box (not extend into clouds below y=0.40)")

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "beetle_metal", logURL: makeTempURL("ff4_top_settle.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.40,
            maxMotionWaitSeconds: 3.50,
            requiredSettleQuietSeconds: 0.24
        )
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgEmpty, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        )
        // Page opens in full at t=2.0 -> enters settle probe, then clouds scroll below at t=2.25 while box is static!
        let probe = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgBox, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        XCTAssertNil(probe)
        let settled = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderTopDialogueOverClouds(skyOffset: 140, lines: ["Crew: Captain, we will", "arrive at Baron shortly."], showBox: true),
                screens: [.fullScreen],
                capturedAtUptime: 2.25,
                forceRefresh: false,
                visualProfile: .retroPixel2D
            )
        )
        XCTAssertEqual(settled?.count, 1, "Static top dialogue over moving clouds must translate immediately at t=2.25 instead of stalling 3.5-5.5s")
        XCTAssertLessThan(RBTranslationSwiftSession.adaptiveIntervalSeconds(thermalState: .nominal, usesDirectMetal: false, unchangedStreak: 5, awaitingSettle: false, hasActiveOverlay: true), 0.60)
    }

    @MainActor
    func testOverlayBackdropOpacityMaskingAndTranslucentSettingRespect() {
        XCTAssertEqual(RBTranslationSettings.defaultSettings.backdropOpacity, 0.94, accuracy: 0.001)

        let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        let block = RBTranslatedTextBlock(
            stableID: "b1",
            sourceText: "Crew: Captain!",
            translatedText: "Équipage : Capitaine !",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.08, y: 0.05, width: 0.60, height: 0.12),
            screenIndex: 0,
            screenOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            lineCount: 1,
            fromCache: false
        )

        var opaquePref = RBTranslationSettings.defaultSettings
        opaquePref.enabled = true
        opaquePref.backdropOpacity = 0.78
        overlay.update(blocks: [block], settings: opaquePref)
        overlay.layoutIfNeeded()
        let boostedAlpha = overlay.subviews.first(where: { !$0.isHidden && $0.backgroundColor != nil })?.backgroundColor?.cgColor.alpha ?? 0.0
        XCTAssertGreaterThanOrEqual(boostedAlpha, 0.90, "Legacy 0.78 preference must mask bright underlying text cleanly")
        XCTAssertTrue(overlay.hasActiveBlocks)

        var translucentPref = opaquePref
        translucentPref.backdropOpacity = 0.35
        overlay.update(blocks: [block], settings: translucentPref)
        let lowAlpha = overlay.subviews.first(where: { !$0.isHidden && $0.backgroundColor != nil })?.backgroundColor?.cgColor.alpha ?? 1.0
        XCTAssertEqual(lowAlpha, 0.35, accuracy: 0.02, "Explicit translucent <0.55 setting must remain translucent")
    }

    @MainActor
    func testSmashModeSelectPrePrefixPunctuationAndCharacterSelectArtifacts() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. `"1P MODE"` above `"se VS MODE"` / `"pre VS MODE"` must NOT fuse together (`Mode 1P se mode VS`),
        //    and far-right watermark punctuation speck (`"OPTION" ... "!"`) must stay `"OPTION"` -> `"Options"`.
        let modeLines = [
            RBRecognizedLine(text: "1P MODE", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.72, y: 0.18, width: 0.18, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "se VS MODE", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.56, y: 0.32, width: 0.22, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedMode = RBTranslationTextGrouper.group(lines: modeLines)
        XCTAssertEqual(groupedMode.count, 2, "Stray lowercase prefix on ALL-CAPS command must never merge 1P MODE + VS MODE")

        let seVSSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "pre", screenNormalizedBox: CGRect(x: 0.52, y: 0.32, width: 0.04, height: 0.04)),
            .init(text: "VS", screenNormalizedBox: CGRect(x: 0.57, y: 0.32, width: 0.06, height: 0.05)),
            .init(text: "MODE", screenNormalizedBox: CGRect(x: 0.64, y: 0.32, width: 0.11, height: 0.05)),
        ]
        let cleanVS = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            seVSSamples, confidence: 0.92, screenIndex: 0, screenOutputRect: full, visualProfile: .textured3D
        )
        XCTAssertEqual(cleanVS.map(\.text), ["VS MODE"])

        let optionPunctSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "OPTION", screenNormalizedBox: CGRect(x: 0.53, y: 0.48, width: 0.14, height: 0.05)),
            .init(text: "!", screenNormalizedBox: CGRect(x: 0.86, y: 0.48, width: 0.02, height: 0.05)),
        ]
        let cleanOption = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            optionPunctSamples, confidence: 0.94, screenIndex: 0, screenOutputRect: full, visualProfile: .textured3D
        )
        XCTAssertEqual(cleanOption.map(\.text), ["OPTION"])
        XCTAssertLessThan(cleanOption[0].screenNormalizedBox.width, 0.16)
        XCTAssertEqual(
            RBTranslationGlossary.lookupContextualUI(
                text: "OPTION!",
                sourceLanguage: "en",
                targetLanguage: "fr",
                context: RBTranslationGlossary.Context(isMenuOrShortLabel: true)
            ),
            "Options"
        )

        // 2. Character select & FF4 cursor/selector artifacts (`- LEVEL :`, `4 EASY >`, `TOTAL` + `HIGH SCORE`, `- New Game`)
        //    must clean up cleanly while preserving genuine multi-item bullet lists (`- Item A`, `- Item B`).
        let charSelectLines = [
            RBRecognizedLine(text: "- LEVEL :", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.54, y: 0.63, width: 0.12, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "4 EASY >", confidence: 0.88, screenNormalizedBox: CGRect(x: 0.70, y: 0.63, width: 0.12, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "TOTAL", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.44, y: 0.83, width: 0.09, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "HIGH SCORE", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.59, y: 0.83, width: 0.16, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedChar = RBTranslationTextGrouper.group(lines: charSelectLines)
        let charTexts = Set(groupedChar.map(\.text))
        XCTAssertTrue(charTexts.contains("LEVEL :"), "Expected LEVEL :, got: \(charTexts)")
        XCTAssertTrue(charTexts.contains("EASY"), "Expected EASY, got: \(charTexts)")
        XCTAssertTrue(charTexts.contains("TOTAL HIGH SCORE"), "TOTAL + HIGH SCORE must join, got: \(charTexts)")

        let ff4Menu = [
            RBRecognizedLine(text: "Load", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.42, y: 0.04, width: 0.16, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "- New Game", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.32, y: 0.15, width: 0.24, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Memo", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.34, y: 0.21, width: 0.18, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedFF4Menu = RBTranslationTextGrouper.group(lines: ff4Menu)
        XCTAssertTrue(groupedFF4Menu.contains { $0.text == "New Game" }, "Isolated cursor `- New Game` should strip spurious dash")
        XCTAssertEqual(
            RBTranslationGlossary.lookupContextualUI(
                text: "Load",
                sourceLanguage: "en",
                targetLanguage: "fr",
                context: RBTranslationGlossary.Context(isMenuOrShortLabel: true)
            ),
            "Charger"
        )

        let bulletList = [
            RBRecognizedLine(text: "- Item One", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.20, y: 0.40, width: 0.25, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "- Item Two", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.20, y: 0.46, width: 0.25, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedBullets = RBTranslationTextGrouper.group(lines: bulletList)
        XCTAssertEqual(groupedBullets.compactMap { $0.segments.first?.text }, ["Item One", "Item Two"])
        XCTAssertEqual(groupedBullets.map { $0.segments.first?.leadingMarker }, ["- ", "- "])
    }

    @MainActor
    func testFF4DialoguesActRaiserLookaheadOrderAndTypographyPolish() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. FF4 multi-line sentence ending with "was imperative. His" must stay joined with "Majesty and his council" (no orphan block).
        let ff4Dialogue = [
            RBRecognizedLine(text: "Cecil: All of you, listen", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.04, width: 0.62, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "well. The raid on Mysidia", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.09, width: 0.65, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "was imperative. His", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.14, width: 0.56, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Majesty and his council", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.19, width: 0.60, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedDialogue = RBTranslationTextGrouper.group(lines: ff4Dialogue)
        XCTAssertEqual(groupedDialogue.count, 1, "Dialogue broken mid-clause at `His / Majesty` must remain 1 coherent block, got: \(groupedDialogue.map(\.text))")

        // 2. Two back-to-back FF4 speaker lines (`Crew: But, Captain !` / `Crew: Surely you don't`) stay separate segments with `\n`.
        let speakerLines = [
            RBRecognizedLine(text: "Crew: But, Captain !", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.04, width: 0.52, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Crew: Surely you don't", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.09, width: 0.58, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "mean...", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.10, y: 0.14, width: 0.22, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedSpeakers = RBTranslationTextGrouper.group(lines: speakerLines)
        XCTAssertEqual(groupedSpeakers.count, 1)
        XCTAssertEqual(groupedSpeakers[0].segments.count, 2, "Second speaker `Crew:` must start its own segment")

        // 3. Lookahead reading-order sort prevents `START Button` (slightly taller caps on Row 4) from jumping ahead of `Press`.
        let actRaiserLookahead = [
            RBRecognizedLine(text: "entry.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.12, y: 0.838, width: 0.12, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.12, y: 0.865, width: 0.10, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "START Button", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.24, y: 0.857, width: 0.28, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let orderedAct = RBTranslationTextGrouper.group(lines: actRaiserLookahead)
        XCTAssertTrue(orderedAct.contains { $0.text.contains("entry.\nPress START Button") } || orderedAct.first?.text.contains("Press START Button") == true, "Got: \(orderedAct.map(\.text))")

        // 4. French typography polish (`".?"` -> `"...?"`, `":..."` -> `" : ..."`, spurious `":"` on comma-ended clause).
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(source: "Crystals...?", translated: "Cristaux.?", targetLanguage: "fr"),
            "Cristaux...?"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(source: "Cecil:...Alright.", translated: "Cecil:...D'accord.", targetLanguage: "fr"),
            "Cecil : ...D'accord."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(source: "Mysidians, who know much about the Crystals,", translated: "Les Mysidiens, qui en savent beaucoup sur les cristaux :", targetLanguage: "fr"),
            "Les Mysidiens, qui en savent beaucoup sur les cristaux,"
        )
    }

    @MainActor
    func testOrthographicLeakGuardStabilizerAndBIOSLogoSuppression() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Apostrophe corruption (`po'erder`), misspelled verbatim leak (`rekindy`), English pronoun leak (`que we`),
        //    trailing uppercase glitch (`CapitaineT`), and Smash command collision (`Mode 1P se mode VS`).
        let diags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: ["We will po'erder the land", "Need to rekindy faith in you!"],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertTrue(diags[0].hasSevereCorruption, "`po'erder` must be flagged as severe OCR apostrophe corruption")
        XCTAssertTrue(diags[1].allMisspelledTokens.contains("rekindy"))
        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Need to rekindy faith in you!",
                translated: "Besoin de rekindy la foi en toi !",
                minorSourceTokens: diags[1].allMisspelledTokens,
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "But, Captain?", translated: "Mais, CapitaineT", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "so that we may", translated: "afin que we peut", sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isTranslationOutputTrustworthy(source: "1P MODE se VS MODE", translated: "Mode 1P se mode VS", sourceLanguage: "en", targetLanguage: "fr"))

        // 2. Stabilizer preserves settled "Baron" against single-glyph drift to "Saron" on provisional follow-up.
        var stabilizer = RBTranslationStabilizer()
        let settledBaron = RBTranslatedTextBlock(
            stableID: "dlg",
            sourceText: "Crew: Captain, we will arrive at Baron shortly.",
            translatedText: "Équipage : Capitaine, nous arriverons bientôt à Baron.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.06, y: 0.03, width: 0.80, height: 0.18),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 2,
            fromCache: false,
            confidence: 0.90,
            qualityScore: 0.92
        )
        let driftedSaron = RBTranslatedTextBlock(
            stableID: "dlg",
            sourceText: "Crew: Captain, we will arrive at Saron shortly.",
            translatedText: "Équipage : Capitaine, nous arriverons bientôt à Saron.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.06, y: 0.03, width: 0.80, height: 0.18),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 2,
            fromCache: false,
            confidence: 0.99,
            qualityScore: 0.92
        )
        _ = stabilizer.update(with: [settledBaron], clearImmediatelyOnEmpty: false, forceReplace: false)
        let afterDrift = stabilizer.update(with: [driftedSaron], clearImmediatelyOnEmpty: false, forceReplace: false, replaceProvisional: true)
        XCTAssertEqual(afterDrift.first?.translatedText, settledBaron.translatedText)

        // 3. PS1 BIOS / hardware brand logos (`SONY / COMPUTER / ENTERTAINMENT`, `Licensed by Sony Computer Entertainment Europe`)
        //    must stay suppressed, while real dialogue containing "computer" or "licensed" stays intact!
        let ps1BIOS = [
            RBRecognizedLine(text: "SONY", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.28, y: 0.22, width: 0.44, height: 0.07), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "COMPUTER", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.30, y: 0.65, width: 0.40, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "ENTERTAINMENT", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.24, y: 0.72, width: 0.52, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertTrue(RBTranslationTextGrouper.group(lines: ps1BIOS).isEmpty, "PS1 hardware boot logo must not translate COMPUTER -> Ordinateur")

        let ps1License = [
            RBRecognizedLine(text: "Licensed by", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.26, y: 0.62, width: 0.48, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Sony Computer Entertainment Europe", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.68, width: 0.68, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertTrue(RBTranslationTextGrouper.group(lines: ps1License).isEmpty, "BIOS licensing screen must stay suppressed")

        let normalComputerDialogue = [
            RBRecognizedLine(text: "Please check the computer", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.12, y: 0.72, width: 0.65, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "before entering the tower.", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.12, y: 0.78, width: 0.65, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(RBTranslationTextGrouper.group(lines: normalComputerDialogue).count, 1)
    }

    @MainActor
    func testSeriousThermalPreservesAccurateOCRAndResponsiveCadence() {
        // 1. Serious thermal pressure must keep `.accurate` OCR enabled (dropping to `.fast` only at `.critical`).
        XCTAssertFalse(RBTranslationPipelineWorker.shouldUseFastOCR(thermalState: .nominal, forceRefresh: false))
        XCTAssertFalse(RBTranslationPipelineWorker.shouldUseFastOCR(thermalState: .fair, forceRefresh: false))
        XCTAssertFalse(RBTranslationPipelineWorker.shouldUseFastOCR(thermalState: .serious, forceRefresh: false))
        XCTAssertTrue(RBTranslationPipelineWorker.shouldUseFastOCR(thermalState: .critical, forceRefresh: false))
        XCTAssertFalse(RBTranslationPipelineWorker.shouldUseFastOCR(thermalState: .critical, forceRefresh: true))

        // 2. Active settle probes under `.serious` and `.fair` must stay sub-250ms (no 840ms stall),
        //    and idle RPG scanning must stay responsive so static windows translate well under 1 second.
        let seriousSettle = RBTranslationSwiftSession.adaptiveIntervalSeconds(
            thermalState: .serious,
            usesDirectMetal: true,
            unchangedStreak: 0,
            awaitingSettle: true,
            hasActiveOverlay: true
        )
        XCTAssertLessThanOrEqual(seriousSettle, 0.25)

        let seriousIdle = RBTranslationSwiftSession.adaptiveIntervalSeconds(
            thermalState: .serious,
            usesDirectMetal: true,
            unchangedStreak: 0,
            awaitingSettle: false,
            hasActiveOverlay: false
        )
        XCTAssertLessThanOrEqual(seriousIdle, 0.40)

        let fairBackoffNoOverlay = RBTranslationSwiftSession.adaptiveIntervalSeconds(
            thermalState: .fair,
            usesDirectMetal: false,
            unchangedStreak: 6,
            awaitingSettle: false,
            hasActiveOverlay: false
        )
        XCTAssertLessThanOrEqual(fairBackoffNoOverlay, 0.65)
    }

    @MainActor
    func testMenuTranslationsStayFrozenAcrossCursorMovesAndClearOnDarkScreenSwitch() async {
        let size = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true

        func renderPillMenu(selectedIdx: Int) -> CGImage {
            let titles = ["1P Game", "Training Mode", "Bonus 1 Practice", "Bonus2 Practice"]
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.05, green: 0.05, blue: 0.08, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                for (idx, title) in titles.enumerated() {
                    let y: CGFloat = 50.0 + CGFloat(idx) * 72.0
                    let pillRect = CGRect(x: 240, y: y, width: 320, height: 36)
                    let bg = (idx == selectedIdx)
                        ? UIColor(red: 0.85, green: 0.08, blue: 0.14, alpha: 1.0)
                        : UIColor(red: 0.46, green: 0.48, blue: 0.72, alpha: 1.0)
                    bg.setFill()
                    UIBezierPath(roundedRect: pillRect, cornerRadius: 14).fill()
                    (title as NSString).draw(at: CGPoint(x: 264, y: y + 4), withAttributes: attrs)
                }
            }.cgImage!
        }

        func renderSecondDarkScreen() -> CGImage {
            UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.02, green: 0.03, blue: 0.05, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: UIColor(red: 0.25, green: 0.85, blue: 0.35, alpha: 1.0),
                ]
                let itemAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 22, weight: .bold),
                    .foregroundColor: UIColor(red: 0.90, green: 0.88, blue: 0.30, alpha: 1.0),
                ]
                ("Language" as NSString).draw(at: CGPoint(x: 80, y: 40), withAttributes: titleAttrs)
                ("English" as NSString).draw(at: CGPoint(x: 80, y: 120), withAttributes: itemAttrs)
                ("French" as NSString).draw(at: CGPoint(x: 80, y: 185), withAttributes: itemAttrs)
                ("German" as NSString).draw(at: CGPoint(x: 80, y: 250), withAttributes: itemAttrs)
            }.cgImage!
        }

        let detector = RBTranslationChangeDetector()
        let sigSel0 = detector.signature(from: renderPillMenu(selectedIdx: 0))!
        let sigSel1 = detector.signature(from: renderPillMenu(selectedIdx: 1))!
        let sigSecondMenu = detector.signature(from: renderSecondDarkScreen())!
        XCTAssertFalse(
            RBTranslationChangeDetector.hasDarkToDarkLayoutShift(previous: sigSel0, current: sigSel1),
            "Moving cursor pill between sibling items must NOT trigger a full screen switch"
        )
        XCTAssertTrue(
            RBTranslationChangeDetector.hasDarkToDarkLayoutShift(previous: sigSel1, current: sigSecondMenu),
            "Switching between two distinct dark-background menus must be detected via peak/cell deltas"
        )

        let mockTranslator = MockGameTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "mupen", logURL: makeTempURL("menu_cursor_freeze.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mockTranslator,
            cache: cache,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.4,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.14
        )

        let imgSel0 = renderPillMenu(selectedIdx: 0)
        let initial = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgSel0, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .textured3D)
        )
        XCTAssertEqual(initial?.count, 4, "All 4 menu items must translate initially, got: \(initial?.map(\.translatedText) ?? [])")

        // Cursor moves from item 0 to item 1: must NEVER erase/drop existing menu translations on the move frame.
        let imgSel1 = renderPillMenu(selectedIdx: 1)
        let onCursorMove = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgSel1, screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .textured3D)
        )
        XCTAssertNil(onCursorMove, "Same-screen highlight move must freeze existing overlay without clearing")

        // Settled frame keeps all 4 menu translations present without disappearing.
        let afterSettle = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgSel1, screens: [.fullScreen], capturedAtUptime: 2.25, forceRefresh: false, visualProfile: .textured3D)
        )
        XCTAssertEqual(afterSettle?.count, 4, "All 4 menu bubbles must stay intact after cursor move, got: \(afterSettle?.map(\.translatedText) ?? [])")

        // Actual dark-to-dark menu switch replaces previous menu immediately.
        let imgSecond = renderSecondDarkScreen()
        let onDarkSwitch = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgSecond, screens: [.fullScreen], capturedAtUptime: 4.0, forceRefresh: false, visualProfile: .textured3D)
        )
        let onDarkSwitchSettled = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: imgSecond, screens: [.fullScreen], capturedAtUptime: 4.25, forceRefresh: false, visualProfile: .textured3D)
        )
        let finalTexts = (onDarkSwitchSettled ?? onDarkSwitch)?.map(\.sourceText) ?? []
        XCTAssertFalse(finalTexts.contains("1P Game"), "Old menu bubbles must clear on dark-to-dark menu switch, got: \(finalTexts)")
        XCTAssertFalse(finalTexts.contains("Training Mode"))
    }

    @MainActor
    func testPartialPortraitRow2SuppressionThreeLetterUnknownCapsGibberishGlossaryAndStabilizer() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Secondary portrait row partially obscured by 1P cursor (`FOX` alone below `MARIO / DK / LINK / SAMUS`)
        //    must still be suppressed as a portrait grid cell so `FOX` -> `Renard` never appears.
        let partialRoster = [
            RBRecognizedLine(text: "MARIO", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.30, y: 0.16, width: 0.08, height: 0.03), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "DK", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.42, y: 0.16, width: 0.05, height: 0.03), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "LINK", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.54, y: 0.16, width: 0.07, height: 0.03), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "SAMUS", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.66, y: 0.16, width: 0.08, height: 0.03), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "FOX", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.55, y: 0.34, width: 0.06, height: 0.03), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "1 Player Game", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.25, y: 0.06, width: 0.22, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedPartialRoster = RBTranslationTextGrouper.group(lines: partialRoster)
        XCTAssertEqual(groupedPartialRoster.map(\.text), ["1 Player Game"], "Partial Row-2 portrait cell FOX must stay suppressed")

        // 2. 3-letter unknown ALL-CAPS OCR noise ("POU") is treated as unknown/non-translatable,
        //    while genuine 3-letter English UI words ("YES", "OFF", "NEW") stay translatable.
        XCTAssertTrue(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("POU", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("YES", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("OFF", languageCode: "en"))
        XCTAssertFalse(RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain("NEW", languageCode: "en"))

        // 3. OCR garbage tokens & cursor artifacts observed in Segment 16 must reject or strip cleanly.
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("HIGK-CDIIE OOOOOOOOTOOOI_"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("Langue;; ; ;;"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("Language;; ; '*"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("CK : i•••'I"))
        XCTAssertTrue(RBTranslationTextGrouper.isLikelyOCRGibberish("NIVEAU-."))

        let noisyStockSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "*STOCK", screenNormalizedBox: CGRect(x: 0.52, y: 0.72, width: 0.11, height: 0.04)),
            .init(text: ":", screenNormalizedBox: CGRect(x: 0.635, y: 0.72, width: 0.015, height: 0.04)),
            .init(text: "i•••'I", screenNormalizedBox: CGRect(x: 0.68, y: 0.72, width: 0.12, height: 0.04)),
        ]
        let cleanedStockLines = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            noisyStockSamples, confidence: 0.90, screenIndex: 0, screenOutputRect: full, visualProfile: .textured3D
        )
        let groupedStock = RBTranslationTextGrouper.group(lines: cleanedStockLines)
        XCTAssertEqual(groupedStock.map(\.text), ["STOCK :"])

        let backupLines = [
            RBRecognizedLine(text: "Backup Clear •", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.28, y: 0.52, width: 0.34, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(RBTranslationTextGrouper.group(lines: backupLines).map(\.text), ["Backup Clear"])

        // 4. Typography polish (`Cecil : . .D'accord.` -> `Cecil : ... D'accord.`) & universal gaming UI glossary.
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(source: "Cecil:...Alright.", translated: "Cecil : . .D'accord.", targetLanguage: "fr"),
            "Cecil : ... D'accord."
        )
        let uiCtx = RBTranslationGlossary.Context(isMenuOrShortLabel: true)
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Characters", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Personnages")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Backup Clear", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Effacer sauvegarde")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "VS Record", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Records VS")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Save Info", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Infos sauvegarde")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Memo", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Mémo")

        // 5. Stabilizer anti-truncation: a higher-scoring single-line truncated OCR read must NEVER replace
        //    an already-validated complete multi-line dialogue translation.
        var stabilizer = RBTranslationStabilizer()
        let fullDlg = RBTranslatedTextBlock(
            stableID: "act_dlg",
            sourceText: "Celui qui a scellé votre pouvoir. Afin de restaurer votre pouvoir, vous devez raviver la foi du peuple.",
            translatedText: "Celui qui a scellé votre pouvoir. Afin de restaurer votre pouvoir, vous devez raviver la foi du peuple.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.10, y: 0.65, width: 0.80, height: 0.25),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4,
            fromCache: false,
            confidence: 0.84,
            qualityScore: 0.82
        )
        let truncatedSub = RBTranslatedTextBlock(
            stableID: "act_dlg",
            sourceText: "Celui qui a scellé votre pouvoir.",
            translatedText: "Celui qui a scellé votre pouvoir.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.10, y: 0.65, width: 0.80, height: 0.08),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.99,
            qualityScore: 0.95
        )
        _ = stabilizer.update(with: [fullDlg], clearImmediatelyOnEmpty: false, forceReplace: false)
        let afterTrunc = stabilizer.update(with: [truncatedSub], clearImmediatelyOnEmpty: false, forceReplace: false, replaceProvisional: true)
        XCTAssertEqual(afterTrunc.first?.translatedText, fullDlg.translatedText)
    }

    @MainActor
    func testSegment17WordOrderAscenderDescenderLeadLineAndIntroClause() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Mixed ascender/descender word heights on the same visual line ("to cancel any letter",
        //    "so that we may establish", "a peaceful land for", "Press START Button") MUST stay intact in order.
        let samplesCancel: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "to", screenNormalizedBox: CGRect(x: 0.16, y: 0.720, width: 0.04, height: 0.026)),
            .init(text: "cancel", screenNormalizedBox: CGRect(x: 0.21, y: 0.716, width: 0.11, height: 0.030)),
            .init(text: "any", screenNormalizedBox: CGRect(x: 0.34, y: 0.724, width: 0.07, height: 0.032)),
            .init(text: "letter", screenNormalizedBox: CGRect(x: 0.43, y: 0.714, width: 0.11, height: 0.032)),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.splitWordSamplesIntoLines(samplesCancel, confidence: 0.92, screenIndex: 0, screenOutputRect: full, visualProfile: .retroPixel2D).map(\.text),
            ["to cancel any letter"]
        )

        let samplesEstablish: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "so", screenNormalizedBox: CGRect(x: 0.16, y: 0.725, width: 0.04, height: 0.022)),
            .init(text: "that", screenNormalizedBox: CGRect(x: 0.21, y: 0.716, width: 0.07, height: 0.031)),
            .init(text: "we", screenNormalizedBox: CGRect(x: 0.29, y: 0.725, width: 0.05, height: 0.022)),
            .init(text: "may", screenNormalizedBox: CGRect(x: 0.35, y: 0.724, width: 0.07, height: 0.032)),
            .init(text: "establish", screenNormalizedBox: CGRect(x: 0.44, y: 0.714, width: 0.16, height: 0.033)),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.splitWordSamplesIntoLines(samplesEstablish, confidence: 0.92, screenIndex: 0, screenOutputRect: full, visualProfile: .retroPixel2D).map(\.text),
            ["so that we may establish"]
        )

        let samplesStart: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "Press", screenNormalizedBox: CGRect(x: 0.16, y: 0.790, width: 0.10, height: 0.030)),
            .init(text: "START", screenNormalizedBox: CGRect(x: 0.28, y: 0.786, width: 0.12, height: 0.034)),
            .init(text: "Button", screenNormalizedBox: CGRect(x: 0.42, y: 0.787, width: 0.12, height: 0.033)),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.splitWordSamplesIntoLines(samplesStart, confidence: 0.92, screenIndex: 0, screenOutputRect: full, visualProfile: .retroPixel2D).map(\.text),
            ["Press START Button"]
        )

        // 2. Lead instruction line ("Press B Button") MUST NEVER be dropped or detached above "To enter any letter".
        let sixLineInstructions = [
            RBRecognizedLine(text: "Press B Button", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.680, width: 0.34, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "To enter any letter", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.16, y: 0.720, width: 0.44, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "you select.", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.16, y: 0.752, width: 0.24, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press Y Button", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.790, width: 0.34, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "to cancel any letter", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.16, y: 0.822, width: 0.46, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "entry.", confidence: 0.91, screenNormalizedBox: CGRect(x: 0.16, y: 0.854, width: 0.14, height: 0.032), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedInstructions = RBTranslationTextGrouper.group(lines: sixLineInstructions)
        XCTAssertEqual(groupedInstructions.count, 1)
        XCTAssertEqual(
            groupedInstructions[0].text,
            "Press B Button To enter any letter you select.\nPress Y Button to cancel any letter entry."
        )

        // 3. Clause opener "But first," must stay merged with "let us go down to earth", unlike "Sir COO".
        let butFirstLines = [
            RBRecognizedLine(text: "But first,", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.720, width: 0.22, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "let us go down to earth", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.756, width: 0.56, height: 0.032), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedButFirst = RBTranslationTextGrouper.group(lines: butFirstLines)
        XCTAssertEqual(groupedButFirst.count, 1)
        XCTAssertEqual(groupedButFirst[0].segments.count, 1)
        XCTAssertEqual(groupedButFirst[0].text, "But first, let us go down to earth")

        let sirCooLines = [
            RBRecognizedLine(text: "Sir COO", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.720, width: 0.18, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "I am the Angel sent to help you.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.16, y: 0.756, width: 0.62, height: 0.032), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedSir = RBTranslationTextGrouper.group(lines: sirCooLines)
        XCTAssertEqual(groupedSir.count, 1)
        XCTAssertEqual(groupedSir[0].segments.count, 2, "Capitalized addressee heading 'Sir COO' must keep its newline break")
    }

    @MainActor
    func testSegment17ButtonProtectionRegisterHarmonizationTypographyAndGlossary() {
        // 1. Preserve existing normalizeForTranslation contract.
        XCTAssertEqual(RBTranslationTextGrouper.normalizeForTranslation("PRESS B BUTTON"), "Press B button")

        // 2. Protect START/SELECT & button syntax before/after neural translation.
        let pStart = RBTranslationTextGrouper.protectButtonPromptsForTranslation(
            "Press START Button once you have created your name.",
            sourceLanguage: "en",
            targetLanguage: "fr"
        )
        XCTAssertTrue(pStart.query.contains("the QSTARTQ button"))
        XCTAssertEqual(
            RBTranslationTextGrouper.restoreProtectedButtonTokens(
                in: "Appuyez sur le QSTARTQ bouton une fois que vous avez créé votre nom.",
                tokens: pStart.tokens,
                targetLanguage: "fr"
            ),
            "Appuyez sur le bouton START une fois que vous avez créé votre nom."
        )

        let pSelect = RBTranslationTextGrouper.protectButtonPromptsForTranslation(
            "Press SELECT to open map.",
            sourceLanguage: "en",
            targetLanguage: "fr"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.restoreProtectedButtonTokens(
                in: "Appuyez sur qselectq pour ouvrir la carte.",
                tokens: pSelect.tokens,
                targetLanguage: "fr"
            ),
            "Appuyez sur SELECT pour ouvrir la carte."
        )

        let pY = RBTranslationTextGrouper.protectButtonPromptsForTranslation(
            "Press Y Button to cancel any letter entry.",
            sourceLanguage: "en",
            targetLanguage: "fr"
        )
        XCTAssertEqual(pY.query, "Press the Y button to cancel any letter entry.")
        XCTAssertEqual(
            RBTranslationTextGrouper.restoreProtectedButtonTokens(
                in: "Appuyez sur la lettre Y Bouton pour annuler toute saisie.",
                tokens: pY.tokens,
                targetLanguage: "fr"
            ),
            "Appuyez sur le bouton Y pour annuler toute saisie."
        )

        // 3. French typography fix for hyphenated "S'il-vous-plaît".
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(source: "Please", translated: "S'il-vous-plaît", targetLanguage: "fr"),
            "S'il vous plaît"
        )

        // 4. Register consistency inside formal dialogue vs informal counter-example.
        let harmonizedFormal = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["Are you awake?", "Sir COO", "I am the Angel sent to help you recover your lost strength."],
            translatedSegments: ["Es-tu réveillé ?", "Monsieur COO", "Je suis l'ange envoyé pour vous aider à retrouver votre force perdue."],
            targetLanguage: "fr"
        )
        XCTAssertEqual(harmonizedFormal[0], "Êtes-vous réveillé ?")

        let unharmonizedInformal = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["Are you ready?", "Let's go!"],
            translatedSegments: ["Es-tu prêt ?", "Allons-y !"],
            targetLanguage: "fr"
        )
        XCTAssertEqual(unharmonizedInformal[0], "Es-tu prêt ?")

        // 5. Universal menu glossary additions.
        let uiCtx = RBTranslationGlossary.Context(isMenuOrShortLabel: true)
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Action mode", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Mode action")
        XCTAssertEqual(RBTranslationGlossary.lookupContextualUI(text: "Story mode", sourceLanguage: "en", targetLanguage: "fr", context: uiCtx), "Mode histoire")
    }

    @MainActor
    func testSegment17ExtendedLatinDiacriticAndDigitForVerbFiltering() {
        // 1. Out-of-alphabet Vietnamese diacritic ("wệ") must fail both OCR diagnostics and trustworthiness gate.
        let diacriticDiag = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: [
                "so that wệ may establish a peaceful land",
                "Cœur d'été déjà prêt",
            ],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertTrue(diacriticDiag[0].hasSevereCorruption)
        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "so that we may establish a peaceful land",
                translated: "établissent que wệ ma terre est un peuple pacifique",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertTrue(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Summer heart already ready",
                translated: "Cœur d'été déjà prêt",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        // Legitimate Vietnamese source/target must remain allowed.
        XCTAssertFalse(RBTranslationVisionEngine.hasUnexpectedExtendedLatinDiacritic("tiếng Việt", expectedLanguage: "vi"))

        // 2. Digit-for-verb ("let us 90 down to earth") must reject while genuine counts ("Find 90 coins", "500 gold") pass!
        let digitVerbDiags = RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: [
                "But first, let us 90 down to earth.",
                "Find 90 coins in 10 seconds.",
                "Pay 500 gold on floor 3/5.",
            ],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertTrue(digitVerbDiags[0].hasSevereCorruption)
        XCTAssertFalse(digitVerbDiags[1].hasSevereCorruption)
        XCTAssertFalse(digitVerbDiags[2].hasSevereCorruption)
        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "But first, let us 90 down to earth.",
                translated: "Mais d'abord, descendons 90 sur terre.",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertTrue(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Find 90 coins.",
                translated: "Trouvez 90 pièces.",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
    }

    @MainActor
    func testSegment17SpriteGhostSuppressionAndExtendedBlinkingArrowImmunity() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Isolated short sprite hallucination in open sky ("Half" / "Demi") next to an active
        //    multi-line dialogue box is suppressed, while standalone menu commands ("To Move", "Yes", "No", "Back") stay intact.
        let sceneWithSpriteGhost = [
            RBRecognizedLine(text: "Half", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.45, y: 0.38, width: 0.07, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Press B Button to enter", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.70, width: 0.56, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "any letter you select.", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.74, width: 0.50, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedNoGhost = RBTranslationTextGrouper.group(lines: sceneWithSpriteGhost)
        XCTAssertEqual(groupedNoGhost.count, 1)
        XCTAssertFalse(groupedNoGhost[0].text.contains("Half"))

        let legitimateButtons = [
            RBRecognizedLine(text: "To Move", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.68, y: 0.12, width: 0.12, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Yes", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.42, y: 0.44, width: 0.07, height: 0.040), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "No", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.42, y: 0.52, width: 0.06, height: 0.040), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Back", confidence: 0.85, screenNormalizedBox: CGRect(x: 0.76, y: 0.30, width: 0.08, height: 0.040), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedValidUI = RBTranslationTextGrouper.group(lines: legitimateButtons)
        XCTAssertEqual(groupedValidUI.count, 4, "Legitimate short UI words must remain translated: \(groupedValidUI.map(\.text))")

        // 2. Blinking `▼` cursor positioned 3 grid rows above the bottom edge of a tall dark dialogue box
        //    must STILL be classified as `isIsolatedBottomIndicatorBlink == true`, AND a static 3-segment
        //    dialogue with moving sky + blinking `▼` must NEVER vanish across 10 consecutive ticks.
        var gA = [UInt8](repeating: 18, count: 32 * 32)
        var pA = [UInt8](repeating: 18, count: 32 * 32)
        for gy in 18...30 {
            for gx in 4...27 {
                gA[gy * 32 + gx] = 62
                pA[gy * 32 + gx] = 225
            }
        }
        var gB = gA
        var pB = pA
        // Toggle 2 cells at gy == 27 (3 rows above maxY == 30) in bottom-center.
        gB[27 * 32 + 15] = 210
        pB[27 * 32 + 15] = 255
        gB[27 * 32 + 16] = 210
        pB[27 * 32 + 16] = 255
        let sigBlinkA = RBTranslationChangeDetector.Signature(grid: gA, peakGrid: pA, gridWidth: 32, gridHeight: 32)
        let sigBlinkB = RBTranslationChangeDetector.Signature(grid: gB, peakGrid: pB, gridWidth: 32, gridHeight: 32)
        let tallBox = CGRect(x: 4.0 / 32.0, y: 18.0 / 32.0, width: 24.0 / 32.0, height: 13.0 / 32.0)
        let blinkEval = RBTranslationChangeDetector.measureROIChange(previous: sigBlinkA, current: sigBlinkB, normalizedBox: tallBox)
        XCTAssertTrue(blinkEval.isIsolatedBottomIndicatorBlink)

        // Pipeline stability check across cyclic A -> B -> A arrow blink + scrolling sky.
        func renderStaticWithBlink(skyX: CGFloat, showArrow: Bool) -> CGImage {
            let size = CGSize(width: 768, height: 672)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.22, green: 0.36, blue: 0.78, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor(white: 0.92, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: skyX.truncatingRemainder(dividingBy: 620), y: 140, width: 120, height: 48))

                UIColor.black.setFill()
                ctx.fill(CGRect(x: 72, y: 440, width: 624, height: 210))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                let lines = [
                    "Are you awake?",
                    "Sir COO",
                    "I am the Angel sent to",
                    "help you recover your",
                    "lost strength.",
                ]
                for (i, line) in lines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: 108, y: 454 + CGFloat(i) * 32), withAttributes: attrs)
                }
                if showArrow {
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: 374, y: 616, width: 16, height: 14))
                }
            }.cgImage!
        }

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("blink_zero_drop.log")),
            outsideRescanIntervalSeconds: 0.40,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.20
        )
        let first = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderStaticWithBlink(skyX: 0, showArrow: false), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(first.count, 1)

        for step in 1...10 {
            let res = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderStaticWithBlink(skyX: CGFloat(step * 45), showArrow: step % 2 == 1),
                    screens: [.fullScreen],
                    capturedAtUptime: 1.0 + Double(step) * 0.25,
                    forceRefresh: false,
                    visualProfile: .retroPixel2D
                )
            )
            if let blocks = res {
                XCTAssertEqual(blocks.count, 1, "Static dialogue with blinking arrow must NEVER disappear at step \(step)")
            }
        }
        XCTAssertEqual(mock.batchCalls, 1, "Static dialogue with blinking arrow must never trigger extra translation calls")
    }

    @MainActor
    func testSegment17TypewriterTailTrimmingAndPass2NonDuplication() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Mid-typing fragment after completed sentence trims cleanly to the closed sentence.
        let midFragBlock = RBGroupedTextBlock(
            id: "s0_b0",
            text: "In order to restore your power, you will need to rekindle the people's faith in you. But fir",
            averageConfidence: 0.90,
            screenNormalizedBox: CGRect(x: 0.14, y: 0.68, width: 0.72, height: 0.16),
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.68, width: 0.72, height: 0.16),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 4
        )
        let trimmedMid = RBTranslationTextGrouper.trimUnfinishedTypewriterTail(in: midFragBlock)
        XCTAssertEqual(trimmedMid?.text, "In order to restore your power, you will need to rekindle the people's faith in you.")

        // Incomplete short typewriter lead ("Now, al") drops to nil while typing.
        let tinyStubBlock = RBGroupedTextBlock(
            id: "s0_b0",
            text: "Now, al",
            averageConfidence: 0.88,
            screenNormalizedBox: CGRect(x: 0.14, y: 0.70, width: 0.22, height: 0.04),
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.70, width: 0.22, height: 0.04),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1
        )
        XCTAssertNil(RBTranslationTextGrouper.trimUnfinishedTypewriterTail(in: tinyStubBlock))

        // Comma-terminated settled RPG clause must NOT be discarded.
        let commaClause = RBGroupedTextBlock(
            id: "s0_b0",
            text: "Mysidians, who know much about the Crystals,",
            averageConfidence: 0.92,
            screenNormalizedBox: CGRect(x: 0.10, y: 0.05, width: 0.78, height: 0.08),
            overlayNormalizedBox: CGRect(x: 0.10, y: 0.05, width: 0.78, height: 0.08),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 2
        )
        XCTAssertEqual(RBTranslationTextGrouper.trimUnfinishedTypewriterTail(in: commaClause)?.text, commaClause.text)

        // 2. End-to-end Pass 2 localized retry on a 2-segment dialogue ("power.\nIn order to restore...")
        //    must NEVER duplicate the first segment's ending word inside segment 2.
        let size = CGSize(width: 768, height: 672)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let twoSegImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let lines = [
                "the one who sealed your",
                "power.",
                "In order to restore",
                "your power, you must go.",
            ]
            for (i, line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: 96, y: 450 + CGFloat(i) * 38), withAttributes: attrs)
            }
        }.cgImage!

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("pass2_nodup.log"))
        )
        let res = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: twoSegImg, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        ) ?? []
        let combined = res.map(\.translatedText).joined(separator: "\n")
        XCTAssertFalse(combined.isEmpty)
        let occurrences = combined.components(separatedBy: "the one who sealed your").count - 1
        XCTAssertLessThanOrEqual(occurrences, 1, "Pass 2 segment replacement must never duplicate prior segment text: \(combined)")
    }

    @MainActor
    func testZeroWrongLanguageDetectionForFrenchMenusGermanSpanishAndEnglishCognates() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Short native French game menu (e.g. PAL French ROM) with target == "fr" and "en" installed:
        //    must NEVER falsely fall back to "en -> fr"!
        let frenchShortMenu = [
            RBRecognizedLine(text: "Nouvelle partie", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.32, y: 0.35, width: 0.36, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Continuer", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.38, y: 0.44, width: 0.24, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Paramètres", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.36, y: 0.53, width: 0.28, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.detectDominantLanguage(
                from: frenchShortMenu,
                preferredSourceLanguage: "auto",
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            ),
            "fr"
        )
        XCTAssertTrue(
            RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                texts: ["Nouvelle partie", "Continuer", "Paramètres"],
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )

        // 2. Authentic French menu without accents ("Nouvelle partie" / "Continuer" / "Sauvegarder"):
        //    confirmed via UITextChecker dictionary guard without false-triggering English cognates.
        XCTAssertTrue(
            RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                texts: ["Nouvelle partie", "Continuer", "Sauvegarder"],
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertFalse(
            RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                texts: ["Beginner", "Normal", "Expert"],
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertFalse(
            RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                texts: ["Pleassurseite a name"],
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )

        // 3. English cognate menus and Story mode MUST continue resolving to "en".
        let englishDifficulty = [
            RBRecognizedLine(text: "Beginner", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.38, y: 0.32, width: 0.24, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Normal", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.40, y: 0.41, width: 0.20, height: 0.05), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Expert", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.40, y: 0.50, width: 0.20, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.detectDominantLanguage(
                from: englishDifficulty,
                preferredSourceLanguage: "auto",
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            ),
            "en"
        )

        // 4. Genuine uninstalled German / Spanish games must NEVER silently misroute to "en".
        let germanDialogue = [
            RBRecognizedLine(text: "Möchtest du dein aktuelles Spiel wirklich fortsetzen?", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.72, height: 0.08), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.detectDominantLanguage(
                from: germanDialogue,
                preferredSourceLanguage: "auto",
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            ),
            "de"
        )
        let spanishDialogue = [
            RBRecognizedLine(text: "¿Deseas guardar tu progreso antes de continuar?", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.72, height: 0.08), screenIndex: 0, screenOutputRect: full),
        ]
        XCTAssertEqual(
            RBTranslationVisionEngine.detectDominantLanguage(
                from: spanishDialogue,
                preferredSourceLanguage: "auto",
                targetLanguage: "fr",
                installedSourceLanguages: ["en"]
            ),
            "es"
        )

        // 5. End-to-end French screen in Auto mode with only "en" installed: 0 translation calls!
        let frScreen = renderSyntheticDialogueImage(lines: ["Nouvelle partie", "Sauvegarder et quitter"])
        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "auto"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("fr_native_skip.log"))
        )
        await worker.updateInstalledSourceLanguages(["en"], forTarget: "fr")
        let blocks = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: frScreen, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        ) ?? []
        XCTAssertTrue(blocks.isEmpty, "Native French game UI must stay untouched without EN->FR translation: \(blocks.map(\.translatedText))")
        XCTAssertEqual(mock.batchCalls, 0)
    }

    func testAutoScriptSwitchFromEnglishTitleToJapaneseDialogue() async {
        // Frame 1: Pure English title menu (locks confirmedSessionSourceLanguage = "en").
        let enTitle = renderSyntheticDialogueImage(
            lines: ["Start New Adventure", "Continue Saved Game", "Configuration Options"],
            size: CGSize(width: 768, height: 576)
        )
        // Frame 2: Japanese dialogue box rendered with clear Hiragana/Katakana + Kanji.
        let size = CGSize(width: 768, height: 576)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let jaDialogue = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 42, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("こんにちは ゆうしゃさま" as NSString).draw(at: CGPoint(x: 64, y: 340), withAttributes: attrs)
            ("つぎの まちへ いこう！" as NSString).draw(at: CGPoint(x: 64, y: 404), withAttributes: attrs)
        }.cgImage!

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "auto"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("en_to_ja_switch.log"))
        )
        await worker.updateInstalledSourceLanguages(["en", "ja"], forTarget: "fr")

        let titleBlocks = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: enTitle, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: false)
        ) ?? []
        XCTAssertFalse(titleBlocks.isEmpty)
        let detected1 = await worker.detectedSourceLanguage()
        XCTAssertEqual(detected1, "en")

        // Switch to Japanese dialogue and advance settle ticks in continuous mode:
        // non-Latin probe must unlock "ja" automatically after EN session lock!
        var jaBlocks: [RBTranslatedTextBlock] = []
        for t in [4.0, 4.25, 4.55] {
            if let out = await worker.processSingleFrame(
                RBTranslationCapturedFrame(cgImage: jaDialogue, screens: [.fullScreen], capturedAtUptime: t, forceRefresh: false)
            ), !out.isEmpty {
                jaBlocks = out
            }
        }
        XCTAssertFalse(jaBlocks.isEmpty, "EN title lock must never blind subsequent Japanese dialogue")
        let detected2 = await worker.detectedSourceLanguage()
        XCTAssertEqual(detected2, "ja")
    }

    func testPass2EnhancedROIBorderPaddingPolarityInversionAndExactRemap() {
        let size = CGSize(width: 640, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        // Tight white-on-black box with edge characters near the ROI perimeter.
        let tightImg = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("Press Y Button to cancel entry." as NSString).draw(at: CGPoint(x: 96, y: 242), withAttributes: attrs)
        }.cgImage!

        let targetROI = CGRect(x: 0.14, y: 0.65, width: 0.72, height: 0.14)
        let enhanced = RBTranslationVisionEngine.makeContrastEnhancedROICropWithInsets(
            from: .cgImage(tightImg),
            normalizedBufferROI: targetROI,
            verticallyFlipped: false,
            verticalAspectBoost: 1.32
        )
        XCTAssertNotNil(enhanced)
        if let enhanced {
            XCTAssertTrue(enhanced.wasInvertedToDarkOnLight, "Bright text on dark box must invert to dark-on-light canvas")
            XCTAssertGreaterThanOrEqual(enhanced.borderFillLuma, 220)
            XCTAssertGreaterThan(enhanced.contentNormalizedRect.minX, 0.03)
            XCTAssertGreaterThan(enhanced.contentNormalizedRect.minY, 0.05)
            XCTAssertLessThan(enhanced.contentNormalizedRect.width, 0.94, "Uniform horizontal padding must surround content")
            XCTAssertLessThan(enhanced.contentNormalizedRect.height, 0.88, "Uniform vertical padding must surround content")
        }

        let engine = RBTranslationVisionEngine()
        let ocr = engine.recognizeEnhancedROI(
            frame: RBTranslationCapturedFrame(cgImage: tightImg, screens: [.fullScreen], visualProfile: .retroPixel2D),
            screen: .fullScreen,
            screenROI: targetROI,
            preferredSourceLanguage: "en",
            targetLanguage: "fr",
            installedSourceLanguages: ["en"],
            sessionDominantLanguage: "en"
        )
        let recognized = ocr.lines.map(\.text).joined(separator: " ")
        XCTAssertTrue(recognized.contains("Press") && recognized.contains("Button") && recognized.contains("entry"), "Got: \(recognized)")
        if let firstBox = ocr.lines.first?.screenNormalizedBox {
            XCTAssertGreaterThanOrEqual(firstBox.minX, targetROI.minX - 0.03)
            XCTAssertLessThanOrEqual(firstBox.maxX, targetROI.maxX + 0.03)
            XCTAssertGreaterThanOrEqual(firstBox.minY, targetROI.minY - 0.03)
            XCTAssertLessThanOrEqual(firstBox.maxY, targetROI.maxY + 0.03)
        }
    }

    func testCJKScrolledDialogueDetectionSpeakerPrefixAndFullwidthSpaces() async {
        // 1. Japanese RPG scrolled dialogue detection via CJK 2-char shingles (no spaces).
        XCTAssertTrue(
            RBTranslationStabilizer.isScrolledOrDifferentDialogue(
                previous: "勇者よ、目を覚ますのだ。闇の魔王が世界を滅ぼそうとしている。",
                candidate: "闇の魔王が世界を滅ぼそうとしている。今すぐ剣を取って旅立つのだ。"
            )
        )
        XCTAssertFalse(
            RBTranslationStabilizer.isScrolledOrDifferentDialogue(
                previous: "勇者よ、目を覚ますのだ。今すぐ剣を取って旅立つのだ。",
                candidate: "勇者よ、目を覚ますのだ。今すぐ剣を取って旅立つのだ。"
            )
        )

        // 2. Fullwidth Japanese speaker colon separation and ideographic space normalization.
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)
        let jaLines = [
            RBRecognizedLine(text: "セシル：よし、みんな", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.50, height: 0.045), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "カイン：いよいよ出発だな！", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.78, width: 0.58, height: 0.045), screenIndex: 0, screenOutputRect: full),
        ]
        let jaBlocks = RBTranslationTextGrouper.group(lines: jaLines)
        XCTAssertEqual(jaBlocks.count, 1)
        XCTAssertEqual(jaBlocks[0].segments.count, 2)
        XCTAssertEqual(jaBlocks[0].text, "セシル：よし、みんな\nカイン：いよいよ出発だな！")
        XCTAssertEqual(
            RBTranslationTextGrouper.normalizeForTranslation("セシル：\u{3000}よし\u{3000}\u{3000}行こう！"),
            "セシル： よし 行こう！"
        )
    }

    func testSessionProperNameProtectionAcrossSentencesAndStandaloneTokenSkip() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Standalone non-translatable hardware/UI tokens skip translateBatch directly.
        XCTAssertTrue(RBTranslationTextGrouper.isNonTranslatableStandaloneToken("1P"))
        XCTAssertTrue(RBTranslationTextGrouper.isNonTranslatableStandaloneToken("OK"))
        XCTAssertTrue(RBTranslationTextGrouper.isNonTranslatableStandaloneToken("HP"))
        XCTAssertFalse(RBTranslationTextGrouper.isNonTranslatableStandaloneToken("Continue"))

        // 2. Inline honorific learns session proper name and shields it in subsequent prose.
        XCTAssertEqual(
            RBTranslationTextGrouper.extractInlineHonorificAllCapsNames(from: "Thank you, Sir COO!"),
            ["COO"]
        )
        let shielded = RBTranslationTextGrouper.protectSessionProperNames(
            "COO must defeat Tanzra!",
            protectedNames: ["COO"]
        )
        XCTAssertEqual(shielded.query, "QNAME0Q must defeat Tanzra!")
        XCTAssertEqual(
            RBTranslationTextGrouper.restoreProtectedButtonTokens(
                in: "QNAME0Q doit vaincre Tanzra !",
                tokens: shielded.tokens,
                targetLanguage: "fr"
            ),
            "COO doit vaincre Tanzra !"
        )

        // 3. End-to-end standalone token ("OK") skip + inline honorific learning + follow-up prose shielding.
        final class ProperNameHostileTranslator: RBTextTranslating, @unchecked Sendable {
            private let lock = NSLock()
            private var _sentQueries: [String] = []
            var sentQueries: [String] { lock.withLock { _sentQueries } }

            func translateBatch(
                _ items: [(id: String, text: String)],
                sourceLanguage: String?,
                targetLanguage: String
            ) async throws -> [String: String] {
                lock.withLock {
                    _sentQueries.append(contentsOf: items.map(\.text))
                }
                var out: [String: String] = [:]
                for item in items {
                    var result = item.text
                    // Hostile MT simulation: would corrupt unshielded "ZACK" into "Directeur général"!
                    if result.contains("ZACK") {
                        result = result.replacingOccurrences(of: "ZACK", with: "Directeur général")
                    }
                    out[item.id] = result
                        .replacingOccurrences(of: "Thank you, Sir", with: "Merci, Monsieur")
                        .replacingOccurrences(of: "will protect Fillmore.", with: "protégera Fillmore.")
                }
                return out
            }

            func checkAvailability(sourceLanguage: String?, targetLanguage: String) async -> RBTranslationAvailabilityState { .installed }
            func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {}
            func supportedLanguageCodes() async -> [String] { ["en", "fr"] }
        }

        let hostileMock = ProperNameHostileTranslator()
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: hostileMock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("proper_name_mem.log"))
        )
        let frame1 = renderSyntheticDialogueImage(lines: ["Thank you, Sir ZACK!"])
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: frame1, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertGreaterThanOrEqual(hostileMock.sentQueries.count, 1)

        let frame2 = renderSyntheticDialogueImage(lines: ["ZACK will protect Fillmore."])
        let res2 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: frame2, screens: [.fullScreen], capturedAtUptime: 4.0, forceRefresh: true)
        ) ?? []
        XCTAssertTrue(hostileMock.sentQueries.contains(where: { $0.contains("QNAME0Q") }), "Session proper name must be shielded before MT: \(hostileMock.sentQueries)")
        XCTAssertTrue(res2.contains(where: { $0.translatedText.contains("ZACK") && !$0.translatedText.contains("Directeur") }), "Protected player name ZACK must stay intact: \(res2.map(\.translatedText))")

        // Verify standalone "1P" / "OK" never trigger translator calls.
        let callsBeforeOK = hostileMock.sentQueries.count
        let okFrame = renderSyntheticDialogueImage(lines: ["OK"])
        _ = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: okFrame, screens: [.fullScreen], capturedAtUptime: 7.0, forceRefresh: true)
        )
        XCTAssertEqual(hostileMock.sentQueries.count, callsBeforeOK, "Standalone OK must not hit translator")

        let groupedStandalone = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "OK", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.45, y: 0.45, width: 0.10, height: 0.05), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(groupedStandalone.count, 1)
    }

    @MainActor
    func testZeroFrictionMenuGlobalDefaultDetectedLanguageQuickPreloadAndLocaleTargetSync() async {
        // 1. Fresh store preserves defaultSettings ("fr"), then syncs targetLanguage once setAppLocale("es")
        //    is called before any explicit user customization, without overriding customized defaults.
        let store = RBTranslationSettingsStore(fileURL: makeTempURL("zero_friction.json"))
        XCTAssertEqual(store.settings(forGameId: "ANY_GAME").targetLanguage, "fr")
        store.setAppLocale("es")
        XCTAssertEqual(store.settings(forGameId: "ANY_GAME").targetLanguage, "es")
        var customized = store.globalDefaults()
        customized.targetLanguage = "fr"
        customized.enabled = true
        store.saveGlobalDefaults(customized)
        store.setAppLocale("de")
        XCTAssertEqual(store.globalDefaults().targetLanguage, "fr")

        // 2. Menu defaults to global persistence (unless game already has override), shows auto-detected
        //    language, prepends it in Models quick-preload, and surfaces 1-tap download row in Section 0!
        final class SpanishSupportedTranslator: RBTextTranslating, @unchecked Sendable {
            func translateBatch(_ items: [(id: String, text: String)], sourceLanguage: String?, targetLanguage: String) async throws -> [String: String] { [:] }
            func checkAvailability(sourceLanguage: String?, targetLanguage: String) async -> RBTranslationAvailabilityState {
                sourceLanguage == "auto" ? .unknown : .supported
            }
            func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {}
            func supportedLanguageCodes() async -> [String] { ["fr", "en", "es", "ja"] }
        }
        let menu = RBTranslationMenuViewController(
            gameId: "GAME_GLOBAL_TEST",
            gameTitle: "Test Game",
            locale: "fr",
            store: store,
            translator: SpanishSupportedTranslator(),
            detectedSourceProvider: { "es" },
            missingModelPairProvider: { (source: "es", target: "fr") },
            onSettingsChanged: { _ in },
            onManualTranslateRequested: {},
            onClearCacheRequested: {}
        )
        menu.loadViewIfNeeded()
        try? await Task.sleep(for: .milliseconds(80))

        let generalRows = menu.tableView(menu.tableView, numberOfRowsInSection: 0)
        XCTAssertEqual(generalRows, 2, "Section 0 must surface 1-tap download row when enabled and detected model is missing")
        let quickDownloadTitle = menu.tableView(menu.tableView, cellForRowAt: IndexPath(row: 1, section: 0)).textLabel?.text ?? ""
        XCTAssertTrue(quickDownloadTitle.contains("Télécharger") && quickDownloadTitle.contains("→"), "Unexpected row 1 title: \(quickDownloadTitle)")

        let langDetail = menu.tableView(menu.tableView, cellForRowAt: IndexPath(row: 0, section: 1)).detailTextLabel?.text
        XCTAssertTrue(langDetail?.contains("Auto (") == true, "Expected auto-detected label, got: \(langDetail ?? "nil")")

        let firstQuickModelText = menu.tableView(menu.tableView, cellForRowAt: IndexPath(row: 1, section: 4)).textLabel?.text ?? ""
        XCTAssertTrue(firstQuickModelText.contains("Espagnol"), "Detected language must be prepended to Models quick-preload, got: \(firstQuickModelText)")

        let scopeFooter = menu.tableView(menu.tableView, titleForFooterInSection: 5) ?? ""
        XCTAssertTrue(scopeFooter.contains(RBTranslationLocale.string("scope_global_hint", locale: "fr")), "Fresh game must default to global settings: \(scopeFooter)")
    }

    @MainActor
    func testSegment18ActRaiserCloudEdgeLockingSettleAndNoBoxShrink() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Dark dialogue ROI whose outer top/left/right cells straddle bright scrolling clouds
        //    must stay locked (changedCells == 0) while clouds move, yet immediately unlock when dismissed!
        var gridA = [UInt8](repeating: 150, count: 32 * 32)
        var peakA = [UInt8](repeating: 180, count: 32 * 32)
        for gy in 21...27 {
            for gx in 4...27 {
                gridA[gy * 32 + gx] = 36
                peakA[gy * 32 + gx] = 220
            }
        }
        // Top, left, right boundary straddling moving bright sky/cloud cells:
        for gx in 3...28 { gridA[20 * 32 + gx] = 110; peakA[20 * 32 + gx] = 135 }
        for gy in 20...27 {
            gridA[gy * 32 + 3] = 115; peakA[gy * 32 + 3] = 140
            gridA[gy * 32 + 28] = 115; peakA[gy * 32 + 28] = 140
        }
        var gridB = gridA
        var peakB = peakA
        // Clouds scroll past those outer boundary cells (both before & after >= 85 luma):
        for gx in 3...28 { gridB[20 * 32 + gx] = 215; peakB[20 * 32 + gx] = 240 }
        for gy in 20...27 {
            gridB[gy * 32 + 3] = 210; peakB[gy * 32 + 3] = 235
            gridB[gy * 32 + 28] = 210; peakB[gy * 32 + 28] = 235
        }
        let sigCloudA = RBTranslationChangeDetector.Signature(grid: gridA, peakGrid: peakA, gridWidth: 32, gridHeight: 32)
        let sigCloudB = RBTranslationChangeDetector.Signature(grid: gridB, peakGrid: peakB, gridWidth: 32, gridHeight: 32)
        let dialogueROI = CGRect(x: 3.0 / 32.0, y: 20.0 / 32.0, width: 26.0 / 32.0, height: 8.0 / 32.0)

        let cloudEdgeEval = RBTranslationChangeDetector.measureROIChange(
            previous: sigCloudA,
            current: sigCloudB,
            normalizedBox: dialogueROI
        )
        XCTAssertEqual(cloudEdgeEval.changedCells, 0, "Bright scrolling clouds along outer edges of dark box must not unlock dialogue")
        XCTAssertEqual(cloudEdgeEval.meanDiff, 0.0, accuracy: 0.001)

        // When the dark dialogue box disappears back into sky, interior cells flip from dark to bright and unlock immediately.
        let gridDismissed = [UInt8](repeating: 155, count: 32 * 32)
        let peakDismissed = [UInt8](repeating: 185, count: 32 * 32)
        let sigDismissed = RBTranslationChangeDetector.Signature(grid: gridDismissed, peakGrid: peakDismissed, gridWidth: 32, gridHeight: 32)
        let dismissedEval = RBTranslationChangeDetector.measureROIChange(
            previous: sigCloudA,
            current: sigDismissed,
            normalizedBox: dialogueROI
        )
        XCTAssertGreaterThan(dismissedEval.changedCells, 10)
        XCTAssertGreaterThan(dismissedEval.meanDiff, 20.0)

        // 2. ActRaiser 5-line layout (`Sir COO` narrower than `"I am the Angel sent to"` below): must remain 1 unified block.
        let fiveLines = [
            RBRecognizedLine(text: "Are you awake?", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.68, width: 0.24, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Sir COO", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.715, width: 0.16, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "I am the Angel sent to", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.750, width: 0.56, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "help you recover your", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.785, width: 0.52, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "lost strength.", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.14, y: 0.820, width: 0.30, height: 0.032), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedFive = RBTranslationTextGrouper.group(lines: fiveLines)
        XCTAssertEqual(groupedFive.count, 1, "5-line ActRaiser dialogue must stay 1 unified block, got: \(groupedFive.map(\.text))")

        // 3. Stabilizer must NEVER shrink a validated complete dialogue box when retaining previous text on a truncated follow-up.
        var stabilizer = RBTranslationStabilizer()
        let fullOverlayRect = CGRect(x: 0.14, y: 0.68, width: 0.72, height: 0.18)
        let validatedFull = RBTranslatedTextBlock(
            stableID: "d_full",
            sourceText: "Are you awake?\nSir COO\nI am the Angel sent to help you recover your lost strength.",
            translatedText: "Êtes-vous réveillé ?\nMonsieur COO\nJe suis l'ange envoyé pour vous aider à retrouver votre force perdue.",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: fullOverlayRect,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 5,
            fromCache: false,
            confidence: 0.95,
            sourceNormalizedBox: fullOverlayRect,
            qualityScore: 0.95
        )
        _ = stabilizer.update(with: [validatedFull])
        let truncatedFollowup = RBTranslatedTextBlock(
            stableID: "d_trunc",
            sourceText: "Are you\nSir COO",
            translatedText: "Êtes-vous\nMonsieur COO",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.14, y: 0.68, width: 0.25, height: 0.07),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 2,
            fromCache: false,
            confidence: 0.88,
            sourceNormalizedBox: CGRect(x: 0.14, y: 0.68, width: 0.25, height: 0.07),
            qualityScore: 0.85
        )
        let afterTrunc = stabilizer.update(with: [truncatedFollowup])
        XCTAssertEqual(afterTrunc.count, 1)
        XCTAssertEqual(afterTrunc[0].overlayNormalizedBox, fullOverlayRect, "Retained complete dialogue must NEVER shrink toward a truncated follow-up box")
        XCTAssertEqual(afterTrunc[0].translatedText, validatedFull.translatedText)

        // 4. End-to-end static dialogue over bright clouds touching top box border + blinking arrow must NEVER disappear or re-translate,
        //    AND an isolated replaced label ("Other" -> "Progress Log") must clear immediately without overlap.
        func renderCloudDialogue(cloudX: CGFloat, showBox: Bool, showArrow: Bool) -> CGImage {
            let size = CGSize(width: 768, height: 672)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.18, green: 0.34, blue: 0.78, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                // Bright cloud band right down to y=444 (touching dialogue top edge at y=440!)
                UIColor(white: 0.96, alpha: 1.0).setFill()
                for i in 0..<5 {
                    let x = (cloudX + CGFloat(i) * 165.0).truncatingRemainder(dividingBy: 720.0)
                    ctx.fill(CGRect(x: x, y: 392, width: 120, height: 52))
                }
                if showBox {
                    UIColor.black.setFill()
                    ctx.fill(CGRect(x: 68, y: 440, width: 632, height: 210))
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .bold),
                        .foregroundColor: UIColor.white,
                    ]
                    let lines = [
                        "Are you awake?",
                        "Sir COO",
                        "I am the Angel sent to",
                        "help you recover your",
                        "lost strength.",
                    ]
                    for (idx, line) in lines.enumerated() {
                        (line as NSString).draw(at: CGPoint(x: 96, y: 452 + CGFloat(idx) * 32), withAttributes: attrs)
                    }
                    if showArrow {
                        UIColor.white.setFill()
                        ctx.fill(CGRect(x: 374, y: 622, width: 16, height: 14))
                    }
                }
            }.cgImage!
        }

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("seg18_cloud_edge.log")),
            outsideRescanIntervalSeconds: 0.40,
            maxMotionWaitSeconds: 3.60
        )
        let firstDial = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderCloudDialogue(cloudX: 0, showBox: true, showArrow: false), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(firstDial.count, 1)
        let expectedDial = firstDial[0].translatedText

        for step in 1...10 {
            let tickRes = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderCloudDialogue(cloudX: CGFloat(step * 42), showBox: true, showArrow: step % 2 == 1),
                    screens: [.fullScreen],
                    capturedAtUptime: 1.0 + Double(step) * 0.25,
                    forceRefresh: false,
                    visualProfile: .retroPixel2D
                )
            )
            if let blocks = tickRes {
                XCTAssertEqual(blocks.count, 1, "Static dialogue with clouds touching border must never clear at step \(step)")
                XCTAssertEqual(blocks[0].translatedText, expectedDial)
            }
        }
        XCTAssertEqual(mock.batchCalls, 1, "Static dialogue must stay locked across 10 cloud/blink ticks")

        // Isolated top-right menu title switching ("Other" -> "Progress Log") must not leave "Other" frozen on top!
        func renderHeaderLabel(_ label: String) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.14, green: 0.16, blue: 0.36, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor.black.setFill()
                ctx.fill(CGRect(x: 340, y: 20, width: 270, height: 56))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                (label as NSString).draw(at: CGPoint(x: 360, y: 30), withAttributes: attrs)
            }.cgImage!
        }

        let headerWorker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("seg18_header_switch.log")),
            outsideRescanIntervalSeconds: 0.40,
            maxMotionWaitSeconds: 3.60,
            requiredSettleQuietSeconds: 0.14
        )
        let h1 = await headerWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderHeaderLabel("Other"), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        )
        XCTAssertEqual(h1?.count, 1)
        let h2a = await headerWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderHeaderLabel("Progress Log"), screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        // Wait for compact single-line settle probe to emit final replacement cleanly:
        let h2b = await headerWorker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderHeaderLabel("Progress Log"), screens: [.fullScreen], capturedAtUptime: 2.25, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        let hFinal = h2b ?? h2a ?? []
        XCTAssertEqual(hFinal.count, 1)
        XCTAssertFalse(hFinal.contains { $0.sourceText == "Other" }, "Replaced isolated header 'Other' must clear immediately: \(hFinal.map(\.sourceText))")

        // 5. End-of-line digit-for-verb artifact ("let us 90") caught while "Level 90" stays untouched.
        XCTAssertTrue(RBTranslationVisionEngine.isDigitForVerbProseArtifact(at: 3, in: ["But", "let", "us", "90"]))
        XCTAssertFalse(RBTranslationVisionEngine.isDigitForVerbProseArtifact(at: 1, in: ["Level", "90"]))
        XCTAssertFalse(RBTranslationVisionEngine.isDigitForVerbProseArtifact(at: 2, in: ["Max", "Level", "90"]))
    }

    @MainActor
    func testSegment18Smash3DWatermarkModeDuelSelectorAndStockStability() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Mixed-case background watermark token prefixed before ALL-CAPS UI command ("Liper VS MODE")
        //    must strip in .textured3D both at WordBoxSample stage and Grouper row-join stage.
        let liperSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "Liper", screenNormalizedBox: CGRect(x: 0.50, y: 0.32, width: 0.07, height: 0.04)),
            .init(text: "VS", screenNormalizedBox: CGRect(x: 0.58, y: 0.32, width: 0.06, height: 0.05)),
            .init(text: "MODE", screenNormalizedBox: CGRect(x: 0.65, y: 0.32, width: 0.11, height: 0.05)),
        ]
        let splitLiper = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            liperSamples,
            confidence: 0.91,
            screenIndex: 0,
            screenOutputRect: full,
            visualProfile: .textured3D
        )
        XCTAssertEqual(splitLiper.map(\.text), ["VS MODE"])

        let rowJoinLines = [
            RBRecognizedLine(text: "Liper", confidence: 0.72, screenNormalizedBox: CGRect(x: 0.50, y: 0.32, width: 0.07, height: 0.04), screenIndex: 0, screenOutputRect: full, foregroundProminence: 0.50),
            RBRecognizedLine(text: "VS MODE", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.58, y: 0.32, width: 0.18, height: 0.05), screenIndex: 0, screenOutputRect: full, foregroundProminence: 0.98),
        ]
        let groupedRow = RBTranslationTextGrouper.group(lines: rowJoinLines)
        XCTAssertFalse(groupedRow.contains { $0.text.contains("Liper") }, "Must never join 'Liper' onto 'VS MODE': \(groupedRow.map(\.text))")
        XCTAssertTrue(groupedRow.contains { $0.text == "VS MODE" })

        // 2. Character select triangle arrow read as "LEVEL: a -EASY" -> ["LEVEL :", "EASY"] (never "Niveau a -facile"),
        //    while mixed-case prose ("a normal") remains intact.
        let levelArrowSamples: [RBTranslationVisionEngine.WordBoxSample] = [
            .init(text: "LEVEL:", screenNormalizedBox: CGRect(x: 0.54, y: 0.63, width: 0.10, height: 0.04)),
            .init(text: "a", screenNormalizedBox: CGRect(x: 0.645, y: 0.63, width: 0.015, height: 0.035)),
            .init(text: "-EASY", screenNormalizedBox: CGRect(x: 0.67, y: 0.63, width: 0.09, height: 0.04)),
        ]
        let splitLevelArrow = RBTranslationVisionEngine.splitWordSamplesIntoLines(
            levelArrowSamples,
            confidence: 0.90,
            screenIndex: 0,
            screenOutputRect: full,
            visualProfile: .textured3D
        )
        XCTAssertEqual(splitLevelArrow.map(\.text), ["LEVEL:", "EASY"])

        let separatedSelectorLine = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "a -EASY", confidence: 0.90, screenNormalizedBox: CGRect(x: 0.67, y: 0.63, width: 0.12, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "a normal day", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.20, y: 0.80, width: 0.25, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertTrue(separatedSelectorLine.contains { $0.text == "EASY" })
        XCTAssertTrue(separatedSelectorLine.contains { $0.text == "a normal day" })

        // 3. Multi-word French ALL-CAPS banners ("MODE DUEL", "MODE 1 JOUEUR") must be skipped as already in target,
        //    while English commands and cognate menus still translate.
        XCTAssertTrue(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["MODE DUEL"], sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertTrue(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["MODE 1 JOUEUR"], sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["MODE SELECT"], sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["VS MODE"], sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["1P MODE"], sourceLanguage: "en", targetLanguage: "fr"))
        XCTAssertFalse(RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(texts: ["Beginner", "Normal", "Expert"], sourceLanguage: "en", targetLanguage: "fr"))

        // 4. Stabilizer resists transient same-prefix OCR confusion ("STOCK :" -> "STOP") when 1P hand passes over,
        //    while genuine option changes ("EASY" -> "HARD", "Slot 1" -> "Slot 2") switch immediately!
        var stabilizer = RBTranslationStabilizer()
        let boxStock = CGRect(x: 0.54, y: 0.71, width: 0.11, height: 0.04)
        let boxLevel = CGRect(x: 0.70, y: 0.63, width: 0.09, height: 0.04)
        let boxSlot = CGRect(x: 0.34, y: 0.34, width: 0.14, height: 0.04)
        let stockBlock = RBTranslatedTextBlock(
            stableID: "st",
            sourceText: "STOCK :",
            translatedText: "Vies",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxStock,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: true,
            confidence: 0.94,
            qualityScore: 0.94
        )
        let easyBlock = RBTranslatedTextBlock(
            stableID: "lv",
            sourceText: "EASY",
            translatedText: "Facile",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxLevel,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: true,
            confidence: 0.94,
            qualityScore: 0.94
        )
        let slot1Block = RBTranslatedTextBlock(
            stableID: "sl",
            sourceText: "Slot 1",
            translatedText: "Emplacement 1",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxSlot,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: true,
            confidence: 0.94,
            qualityScore: 0.94
        )
        _ = stabilizer.update(with: [stockBlock, easyBlock, slot1Block])

        let transientStop = RBTranslatedTextBlock(
            stableID: "st2",
            sourceText: "STOP",
            translatedText: "Arrêter",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxStock,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.85,
            qualityScore: 0.85
        )
        let hardBlock = RBTranslatedTextBlock(
            stableID: "lv2",
            sourceText: "HARD",
            translatedText: "Difficile",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxLevel,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.94,
            qualityScore: 0.94
        )
        let slot2Block = RBTranslatedTextBlock(
            stableID: "sl2",
            sourceText: "Slot 2",
            translatedText: "Emplacement 2",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: boxSlot,
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false,
            confidence: 0.94,
            qualityScore: 0.94
        )
        let next = stabilizer.update(with: [transientStop, hardBlock, slot2Block])
        XCTAssertTrue(next.contains { $0.translatedText == "Vies" }, "STOCK : ('Vies') must resist transient STOP glitch")
        XCTAssertFalse(next.contains { $0.translatedText == "Arrêter" })
        XCTAssertTrue(next.contains { $0.translatedText == "Difficile" }, "EASY -> HARD must switch immediately")
        XCTAssertTrue(next.contains { $0.translatedText == "Emplacement 2" }, "Slot 1 -> Slot 2 must switch immediately")
    }

    @MainActor
    func testLightDialoguePanelMinGridChangeDetectionAndExpansion() {
        func renderFrame(dialogueLines: [String], fadeGray: CGFloat? = nil) -> CGImage {
            let size = CGSize(width: 480, height: 320)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                if let gray = fadeGray {
                    UIColor(white: gray, alpha: 1.0).setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    return
                }
                UIColor(red: 0.24, green: 0.72, blue: 0.22, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))

                // Bright cream/yellow dialogue box covering bottom third (dark text on light panel).
                let panelRect = CGRect(x: 16, y: 204, width: 448, height: 102)
                UIColor(red: 0.97, green: 0.94, blue: 0.59, alpha: 1.0).setFill()
                ctx.fill(panelRect)

                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 20, weight: .bold),
                    .foregroundColor: UIColor(white: 0.04, alpha: 1.0),
                ]
                for (idx, line) in dialogueLines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: 28, y: 214 + CGFloat(idx) * 28), withAttributes: attrs)
                }
            }.cgImage!
        }

        let detector = RBTranslationChangeDetector()
        let sigGrass = detector.signature(from: {
            let size = CGSize(width: 480, height: 320)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.24, green: 0.72, blue: 0.22, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }.cgImage!
        }())!
        let sigPartial = detector.signature(from: renderFrame(dialogueLines: ["We live i"]))!
        let sigFull = detector.signature(from: renderFrame(dialogueLines: [
            "We live in the city, but",
            "we wanted to show our son",
            "the country on this trip.",
        ]))!
        let sigFade = detector.signature(from: renderFrame(dialogueLines: [], fadeGray: 0.14))!

        XCTAssertEqual(sigPartial.minGrid.count, sigPartial.grid.count)
        let partialBox = CGRect(x: 0.05, y: 0.65, width: 0.28, height: 0.10)
        let lumaPartial = RBTranslationChangeDetector.roiLumaRange(in: sigPartial, normalizedBox: partialBox)
        XCTAssertGreaterThanOrEqual(Int(lumaPartial.maxPeak) - Int(lumaPartial.minLuma), 140)

        let detectedRegion = RBTranslationChangeDetector.changedHighContrastTextRegion(
            previous: sigGrass,
            current: sigPartial
        )
        XCTAssertNotNil(detectedRegion, "Opening light dialogue panel must trigger changedHighContrastTextRegion")

        let expanded = RBTranslationChangeDetector.expandDarkDialoguePanelBounds(
            in: sigPartial,
            from: partialBox,
            maxExtraHeight: 0.28
        )
        XCTAssertGreaterThanOrEqual(expanded.width, 0.75, "Light panel expansion must extend rightward across full dialogue box")
        XCTAssertGreaterThanOrEqual(expanded.minY, 0.56, "Expansion must not leak upward into gameplay grass")

        XCTAssertTrue(sigFade.isLowContrastTransition)
        XCTAssertFalse(sigFade.isUniformDark)
        XCTAssertFalse(sigFull.isLowContrastTransition)
    }

    @MainActor
    func testLightPanelPipelineTypewriterSettleAndFragmentReplacement() async {
        func renderLightDialogue(lines: [String], spriteShift: CGFloat = 0, fadeDark: Bool = false) -> CGImage {
            let size = CGSize(width: 720, height: 480)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                if fadeDark {
                    UIColor(white: 0.13, alpha: 1.0).setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    return
                }
                UIColor(red: 0.22, green: 0.68, blue: 0.20, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor(red: 0.12, green: 0.35, blue: 0.85, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 120 + spriteShift, y: 110, width: 42, height: 42))

                UIColor(red: 0.98, green: 0.94, blue: 0.58, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 24, y: 300, width: 672, height: 156))

                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor(white: 0.04, alpha: 1.0),
                ]
                for (i, line) in lines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: 42, y: 318 + CGFloat(i) * 40), withAttributes: attrs)
                }
            }.cgImage!
        }

        // 1. Live settle over light-panel typewriter typing ("If" -> full 2-line sentence) + fade clear.
        let mock1 = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker1 = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock1,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("light_settle.log")),
            outsideRescanIntervalSeconds: 0.30,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.18
        )
        _ = await worker1.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: []), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        let wait1 = await worker1.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: ["If"]), screens: [.fullScreen], capturedAtUptime: 1.25, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        XCTAssertNil(wait1, "Opening light dialogue box must probe settle instead of locking 'If'")
        XCTAssertEqual(mock1.batchCalls, 0)

        let wait2 = await worker1.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: ["We live in the city,", "and we love this farm."]), screens: [.fullScreen], capturedAtUptime: 1.42, forceRefresh: false, visualProfile: .retroPixel2D)
        )
        XCTAssertNil(wait2, "Actively typing lines on light box must wait for quiet settle")

        let settled = await worker1.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: ["We live in the city,", "and we love this farm."], spriteShift: 24), screens: [.fullScreen], capturedAtUptime: 1.65, forceRefresh: false, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(settled.count, 1)
        XCTAssertTrue(settled[0].sourceText.contains("city") && settled[0].sourceText.contains("farm"), "Full settled light-box dialogue expected, got: \(settled.map(\.sourceText))")

        let faded = await worker1.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: [], fadeDark: true), screens: [.fullScreen], capturedAtUptime: 2.0, forceRefresh: false, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertTrue(faded.isEmpty, "Low-contrast dark fade transition must clear light-box overlay immediately")

        // 2. Fragment replacement: even if a narrow line-1 fragment ("We live i") gets locked first,
        //    subsequent completion ("We live in the city," / "but we came on this trip.") replaces it completely!
        let mock2 = MockGameTranslator(prefix: "[FR] ")
        let worker2 = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock2,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("light_replace.log")),
            outsideRescanIntervalSeconds: 0.25,
            maxMotionWaitSeconds: 0.0
        )
        let fragRes = await worker2.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: ["We live in"]), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(fragRes.count, 1)

        let fullRes = await worker2.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderLightDialogue(lines: ["We live in the city,", "but we came on this trip."]), screens: [.fullScreen], capturedAtUptime: 1.5, forceRefresh: false, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(fullRes.count, 1)
        XCTAssertTrue(fullRes[0].sourceText.contains("trip"), "Expanded multi-line light dialogue must replace locked fragment, got: \(fullRes.map(\.sourceText))")
    }

    @MainActor
    func testTranslucentBoxPeriodicIdleAnimationDoesNotBlinkOrWipe() async {
        func renderTranslucentIdle(phase: Int) -> CGImage {
            let size = CGSize(width: 720, height: 480)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                // Background grass shifting subtly in a 3-frame idle cycle beneath translucent box.
                UIColor(red: 0.20, green: 0.66, blue: 0.20, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                let grassTone: CGFloat = (phase % 3 == 0) ? 0.45 : ((phase % 3 == 1) ? 0.80 : 0.62)
                UIColor(red: 0.16, green: grassTone, blue: 0.18, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 90 + CGFloat((phase % 3) * 18), y: 330, width: 120, height: 110))

                // Translucent cream dialogue panel (~88% opacity).
                UIColor(red: 0.98, green: 0.94, blue: 0.60, alpha: 0.88).setFill()
                ctx.fill(CGRect(x: 24, y: 300, width: 672, height: 156))

                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 27, weight: .bold),
                    .foregroundColor: UIColor(white: 0.04, alpha: 1.0),
                ]
                ("Since he left you the farm," as NSString).draw(at: CGPoint(x: 42, y: 318), withAttributes: attrs)
                ("it's yours if you want it." as NSString).draw(at: CGPoint(x: 42, y: 360), withAttributes: attrs)

                // Blinking cyan diamond cursor in bottom-right corner of the box.
                if phase % 2 == 0 {
                    UIColor.cyan.setFill()
                    ctx.fill(CGRect(x: 658, y: 424, width: 18, height: 18))
                }
            }.cgImage!
        }

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("translucent_cyclic.log")),
            outsideRescanIntervalSeconds: 0.35,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.22
        )

        let first = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: renderTranslucentIdle(phase: 0), screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true, visualProfile: .retroPixel2D)
        ) ?? []
        XCTAssertEqual(first.count, 1)

        for step in 1...12 {
            let out = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderTranslucentIdle(phase: step),
                    screens: [.fullScreen],
                    capturedAtUptime: 1.0 + Double(step) * 0.20,
                    forceRefresh: false,
                    visualProfile: .retroPixel2D
                )
            )
            if let blocks = out {
                XCTAssertEqual(blocks.count, 1, "Translucent static dialogue must never blink out to empty at step \(step)")
            }
        }
        XCTAssertLessThanOrEqual(mock.batchCalls, 1, "Periodic idle translucency shimmer must not trigger extra translation calls")
    }

    @MainActor
    func testOffsetSpeakerTabSeparationBulletStripRegisterAndOverlayMasking() {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Offset right-aligned speaker tab ("• Old Man" / "Father") above wide dialogue stays separate
        //    AND isolated stray leading bullet is stripped, whereas left-aligned "Sir COO" stays inside box
        //    and multi-item bulleted lists preserve "• ".
        let offsetDialogueLines = [
            RBRecognizedLine(text: "• Father", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.54, y: 0.58, width: 0.14, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "We live in the city, so we", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.05, y: 0.65, width: 0.78, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "wanted to visit the country.", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.05, y: 0.70, width: 0.72, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedOffset = RBTranslationTextGrouper.group(lines: offsetDialogueLines)
        XCTAssertEqual(groupedOffset.count, 2, "Offset speaker tab must remain separate from dialogue below: \(groupedOffset.map(\.text))")
        XCTAssertEqual(groupedOffset[0].text, "Father", "Isolated stray bullet on speaker tab must be stripped")
        XCTAssertEqual(groupedOffset[1].text, "We live in the city, so we wanted to visit the country.")

        let multiBulletList = [
            RBRecognizedLine(text: "• Attack", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.20, y: 0.40, width: 0.22, height: 0.04), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "• Magic", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.20, y: 0.48, width: 0.20, height: 0.04), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedBullets = RBTranslationTextGrouper.group(lines: multiBulletList)
        XCTAssertEqual(groupedBullets.map(\.text), ["• Attack", "• Magic"])

        let leftAlignedActRaiserHeader = [
            RBRecognizedLine(text: "Sir COO", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.72, width: 0.14, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "I am the Angel sent to help.", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.14, y: 0.76, width: 0.58, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedHeader = RBTranslationTextGrouper.group(lines: leftAlignedActRaiserHeader)
        XCTAssertEqual(groupedHeader.count, 1, "Left-aligned ActRaiser heading must remain inside the dialogue block")

        // 2. Generic French vouvoiement register harmonization for mixed "votre/tes" within a single segment.
        let harmonizedSingle = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["Do you have your bag? Let's call your parents."],
            translatedSegments: ["Avez-vous votre sac ? Appelons tes parents."],
            targetLanguage: "fr"
        )
        XCTAssertEqual(harmonizedSingle, ["Avez-vous votre sac ? Appelons vos parents."])

        let untouchedFamiliar = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["Do you have your bag? Call your parents."],
            translatedSegments: ["Tu as ton sac ? Appelle tes parents."],
            targetLanguage: "fr"
        )
        XCTAssertEqual(untouchedFamiliar, ["Tu as ton sac ? Appelle tes parents."])

        let untouchedYATIl = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["Is there a chance? Bring your letter."],
            translatedSegments: ["Y a-t-il une chance que vous veniez ? Apportez ta lettre."],
            targetLanguage: "fr"
        )
        XCTAssertEqual(untouchedYATIl, ["Y a-t-il une chance que vous veniez ? Apportez votre lettre."])

        // 3. Standalone label pill width covers full original English word ("Mother" -> "Mère").
        let motherBlock = RBTranslatedTextBlock(
            stableID: "spk",
            sourceText: "Mother",
            translatedText: "Mère",
            targetLanguage: "fr",
            isRightToLeft: false,
            overlayNormalizedBox: CGRect(x: 0.56, y: 0.58, width: 0.11, height: 0.044),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 1,
            fromCache: false
        )
        let motherFrame = RBTranslationOverlayView.computeOverlayFrame(
            for: motherBlock,
            in: CGRect(x: 0, y: 0, width: 1000, height: 500)
        )
        XCTAssertGreaterThanOrEqual(motherFrame.width, 110 + 12, "Speaker pill must pad wide enough to mask original English word cleanly")

        // 4. Apostrophe-digit OCR corruption (`'11`, `you'11`, `l'Il`) detection and candidate resolution.
        XCTAssertTrue(RBTranslationVisionEngine.hasApostropheDigitCorruption("'11"))
        XCTAssertTrue(RBTranslationVisionEngine.hasApostropheDigitCorruption("you'11"))
        XCTAssertTrue(RBTranslationVisionEngine.hasApostropheDigitCorruption("I'11"))
        XCTAssertTrue(RBTranslationVisionEngine.hasApostropheDigitCorruption("l'Il"))
        XCTAssertFalse(RBTranslationVisionEngine.hasApostropheDigitCorruption("'98"))
        XCTAssertFalse(RBTranslationVisionEngine.hasApostropheDigitCorruption("5'11"))
        XCTAssertFalse(RBTranslationVisionEngine.hasApostropheDigitCorruption("you'll"))

        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Now, you'11 be fine.",
                translated: "Maintenant, vous '11",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )
        XCTAssertTrue(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Now, you'll be fine.",
                translated: "Maintenant, vous irez bien.",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )

        let resolvedCandidates = RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
            [
                RBRecognizedLine(
                    text: "Old Wnn",
                    confidence: 0.74,
                    screenNormalizedBox: CGRect(x: 0.54, y: 0.58, width: 0.14, height: 0.04),
                    screenIndex: 0,
                    screenOutputRect: full,
                    alternativeTexts: ["Old Man"]
                ),
            ],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertEqual(resolvedCandidates.first?.text, "Old Man")
    }

    func testSegment21SpeakerTagsContractionRepairDenseClusterAndImmediateDialogueEviction() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. FF4-style Title Case speaker tags ("Baigan:", "Rydia:", "Golbez:") must not trigger spell
        //    corruption or cause isTranslationOutputTrustworthy to silently drop the entire dialogue block.
        let speakerDiag = await RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: ["Baigan: I am glad you could come.", "Rydia: Wait for me!"],
            languageCode: "en",
            visualProfile: .retroPixel2D
        )
        XCTAssertEqual(speakerDiag.count, 2)
        XCTAssertFalse(speakerDiag[0].hasSevereCorruption)
        XCTAssertEqual(speakerDiag[0].misspelledWords, 0, "Speaker tag Baigan: should not inflate misspelledWords: \(speakerDiag[0].allMisspelledTokens)")
        XCTAssertEqual(speakerDiag[1].misspelledWords, 0)
        XCTAssertTrue(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Baigan: I am glad you could come.",
                translated: "Baigan : Je suis ravi que vous soyez venu.",
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )

        // 2. Retro pixel apostrophe read as `!` ("wouldn! T", "don! t", "we! ve") is repaired before
        //    Apple Translation without corrupting real exclamation sentences.
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroContractionBangArtifacts("who wouldn! T be?"),
            "who wouldn't be?"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroContractionBangArtifacts("I don! t know why we! ve waited."),
            "I don't know why we've waited."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroContractionBangArtifacts("Captain! That's enough!"),
            "Captain! That's enough!"
        )

        // 3. Lowercase prose continuations & non-HUD short numbered slots stay joined horizontally across
        //    wide pixel kerning gaps while counters and adjacent character portrait columns remain split.
        let joinedPrompt = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "Start a", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.25, y: 0.35, width: 0.14, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "new game.", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.445, y: 0.35, width: 0.19, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(joinedPrompt.map(\.text), ["Start a new game."])

        let joinedSlot = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "Slot", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.30, y: 0.45, width: 0.08, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "1", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.42, y: 0.45, width: 0.025, height: 0.036), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(joinedSlot.map(\.text), ["Slot 1"])

        let splitPortraits = RBTranslationTextGrouper.group(lines: [
            RBRecognizedLine(text: "YOSHI", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.30, y: 0.40, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "KIRBY", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.44, y: 0.40, width: 0.09, height: 0.032), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "FOX", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.58, y: 0.40, width: 0.06, height: 0.032), screenIndex: 0, screenOutputRect: full),
        ])
        XCTAssertEqual(splitPortraits.map(\.text), ["YOSHI", "KIRBY", "FOX"])

        XCTAssertEqual(
            RBTranslationGlossary.lookupContextualUI(
                text: "Slot",
                sourceLanguage: "en",
                targetLanguage: "fr",
                context: RBTranslationGlossary.Context(isMenuOrShortLabel: true)
            ),
            "Emplacement"
        )

        // 4. Mid-sentence vowel-dropped OCR typo ("Crstals") triggers consonant-cluster retry flag while
        //    clean Title Case proper names remain unflagged.
        XCTAssertTrue(RBTranslationVisionEngine.hasDenseConsonantCluster("Crstals"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Crystals"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Cecil"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Baron"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Mysidians"))

        let crstalDiag = await RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: ["Do you know about the Crstals.", "Baron and the Mysidians trust Cecil."],
            languageCode: "en",
            visualProfile: .textured3D
        )
        XCTAssertGreaterThanOrEqual(crstalDiag[0].misspelledWords, 1)
        XCTAssertEqual(crstalDiag[1].misspelledWords, 0)

        // 5. Closing or scrolling a JRPG dialogue box evicts the previous French overlay immediately instead
        //    of lingering during settle.
        func renderRPGFrame(dialogueLines: [String]?) -> CGImage {
            let size = CGSize(width: 720, height: 480)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                UIColor(red: 0.28, green: 0.58, blue: 0.24, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                guard let dialogueLines else { return }
                UIColor(red: 0.04, green: 0.06, blue: 0.34, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 24, y: 24, width: 672, height: 156))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 28, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                for (i, line) in dialogueLines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: 42, y: 42 + CGFloat(i) * 40), withAttributes: attrs)
                }
            }.cgImage!
        }

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "beetle_metal", logURL: makeTempURL("rpg_evict.log")),
            outsideRescanIntervalSeconds: 0.30,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.16
        )

        let f1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderRPGFrame(dialogueLines: ["Baigan: I am glad", "you could come."]),
                screens: [.fullScreen],
                capturedAtUptime: 1.0,
                forceRefresh: false,
                visualProfile: .textured3D
            )
        )
        let settledRPG: [RBTranslatedTextBlock]
        if let f1 {
            settledRPG = f1
        } else {
            settledRPG = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderRPGFrame(dialogueLines: ["Baigan: I am glad", "you could come."]),
                    screens: [.fullScreen],
                    capturedAtUptime: 1.25,
                    forceRefresh: false,
                    visualProfile: .textured3D
                )
            ) ?? []
        }
        XCTAssertEqual(settledRPG.count, 1, "Initial Baigan dialogue should settle cleanly: \(settledRPG.map(\.translatedText))")

        // Box dismissed (dark navy panel -> bright green grass backdrop polarity shift).
        let dismissed = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderRPGFrame(dialogueLines: nil),
                screens: [.fullScreen],
                capturedAtUptime: 1.50,
                forceRefresh: false,
                visualProfile: .textured3D
            )
        )
        XCTAssertNotNil(dismissed)
        XCTAssertTrue(dismissed?.isEmpty ?? false, "Closing RPG dialogue box must evict stale overlay immediately")
    }

    func testSegment23FF4StretchedOCRContractionsColonHygieneEvictionAndOverlay() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Ultra-wide stretched landscape renderView capture (> 1.85:1, e.g. 932x430 iPhone 16 Pro)
        //    gently restores vertical height to ~1.60:1 while leaving standard 16:9 / 4:3 untouched.
        let wideDims = RBTranslationMetalCapture.isolatedCaptureDimensions(
            boundsSize: CGSize(width: 932, height: 430),
            nativeScale: 3.0,
            maxDimension: 1024
        )
        XCTAssertEqual(wideDims.width, 1024)
        XCTAssertGreaterThanOrEqual(wideDims.height, 636, "2.17:1 stretched retro viewport must restore height to ~640px for OCR")
        XCTAssertLessThanOrEqual(wideDims.height, 644)

        let std16x9 = RBTranslationMetalCapture.isolatedCaptureDimensions(
            boundsSize: CGSize(width: 800, height: 450),
            nativeScale: 2.0,
            maxDimension: 1024
        )
        XCTAssertEqual(std16x9.width, 1024)
        XCTAssertEqual(std16x9.height, 576, "Native 16:9 viewport must preserve exact aspect ratio")

        // 2. Retro spaced apostrophe contractions (`I' m`, `Don' t`, `you' ll`, `you' 11`) are repaired
        //    before spell-checking so full dialogues never falsely trigger severe corruption drops.
        let kainRaw = [
            RBRecognizedLine(text: "Cecil:I' m sorry, Kain.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.08, y: 0.12, width: 0.56, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Kain:Don' t worry. After we", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.08, y: 0.175, width: 0.68, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "finish this task, you' 11", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.08, y: 0.230, width: 0.64, height: 0.042), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "be flying again in no time.", confidence: 0.92, screenNormalizedBox: CGRect(x: 0.08, y: 0.285, width: 0.66, height: 0.042), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedKain = RBTranslationTextGrouper.group(lines: kainRaw)
        XCTAssertEqual(groupedKain.count, 1)
        XCTAssertEqual(
            groupedKain[0].text,
            "Cecil: I'm sorry, Kain.\nKain: Don't worry. After we finish this task, you'll be flying again in no time."
        )
        let kainDiag = await RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
            texts: groupedKain.map(\.text),
            languageCode: "en",
            visualProfile: .textured3D
        )
        XCTAssertFalse(kainDiag[0].hasSevereCorruption, "Repaired retro spaced contractions must never trigger severe corruption")
        XCTAssertEqual(RBTranslationTextGrouper.repairRetroSpacedContractions("Height 5'11 in '98"), "Height 5'11 in '98")

        // 3. Systemic retro comma->colon OCR confusions repair cleanly while preserving real speaker tags,
        //    warning labels, times, and ALL-CAPS setting keys.
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Crew: Captain: we'll arrive at Baron soon."),
            "Crew: Captain, we'll arrive at Baron soon."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("I mean, orders are orders: but killing innocent people"),
            "I mean, orders are orders, but killing innocent people"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Mysidians: who know much about the Crystals:"),
            "Mysidians, who know much about the Crystals,"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Cecil: Yes: Your Majesty."),
            "Cecil: Yes, Your Majesty."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("some: even displeased."),
            "some, even displeased."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Baigan: Forgive me:"),
            "Baigan: Forgive me,"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Warning: do not turn off the power."),
            "Warning: do not turn off the power."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("LEVEL : EASY"),
            "LEVEL : EASY"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Time: 12:30"),
            "Time: 12:30"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroCommaAsColonArtifacts("Hero: Hi! Guard: Stop!"),
            "Hero: Hi! Guard: Stop!"
        )

        // Top-anchored speaker dialogue line (`Crew: Yes, sir.`) must NEVER be rejected by isGameplayHUD.
        XCTAssertFalse(
            RBTranslationTextGrouper.isGameplayHUD(
                "Crew: Yes, sir.",
                overlayBox: CGRect(x: 0.08, y: 0.095, width: 0.36, height: 0.042),
                lineCount: 1,
                averageConfidence: 0.55
            )
        )

        // 4. Impossible 3-consonant onsets (`Crtal`), mid-word casing glitches (`MaJesty`), glued CamelCase
        //    corruption leaks (`CreuiSo` -> `CreuiTant`), and same-segment `Et toi ? Vous...` register.
        XCTAssertTrue(RBTranslationVisionEngine.hasDenseConsonantCluster("Crtal"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Crystal"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Strength"))
        XCTAssertFalse(RBTranslationVisionEngine.hasDenseConsonantCluster("Chrono"))

        let resolvedMajesty = await MainActor.run {
            RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
                [
                    RBRecognizedLine(
                        text: "Kain: Your MaJesty, I beg you.",
                        confidence: 0.90,
                        screenNormalizedBox: CGRect(x: 0.08, y: 0.12, width: 0.65, height: 0.045),
                        screenIndex: 0,
                        screenOutputRect: full
                    ),
                    RBRecognizedLine(
                        text: "PlayStation ActRaiser BombRing McDonald",
                        confidence: 0.95,
                        screenNormalizedBox: CGRect(x: 0.08, y: 0.22, width: 0.65, height: 0.045),
                        screenIndex: 0,
                        screenOutputRect: full
                    ),
                ],
                languageCode: "en",
                visualProfile: .textured3D
            )
        }
        XCTAssertEqual(resolvedMajesty[0].text, "Kain: Your Majesty, I beg you.")
        XCTAssertEqual(resolvedMajesty[1].text, "PlayStation ActRaiser BombRing McDonald")

        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "CreuiSo many monsters",
                translated: "CreuiTant de monstres",
                minorSourceTokens: ["CreuiSo"],
                sourceLanguage: "en",
                targetLanguage: "fr"
            )
        )

        let harmonizedEtVous = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
            sourceSegments: ["King: And you? You question my command?"],
            translatedSegments: ["Roi : Et toi ? Vous remettez en question mon commandement ?"],
            targetLanguage: "fr"
        )
        XCTAssertEqual(harmonizedEtVous, ["Roi : Et vous ? Vous remettez en question mon commandement ?"])

        // 5. Trimming a multi-line unfinished typewriter block shrinks overlay box height so trimmed lower
        //    lines are never hidden behind a dark backdrop with no translation.
        let twoLinePartial = RBGroupedTextBlock(
            id: "s0_b0",
            text: "Crew: More incoming ! Cecil: Dam",
            averageConfidence: 0.92,
            screenNormalizedBox: CGRect(x: 0.08, y: 0.10, width: 0.56, height: 0.14),
            overlayNormalizedBox: CGRect(x: 0.08, y: 0.10, width: 0.56, height: 0.14),
            screenIndex: 0,
            screenOutputRect: full,
            lineCount: 2
        )
        let trimmedTwoLine = RBTranslationTextGrouper.trimUnfinishedTypewriterTail(in: twoLinePartial)
        XCTAssertEqual(trimmedTwoLine?.text, "Crew: More incoming !")
        XCTAssertLessThan(
            trimmedTwoLine?.overlayNormalizedBox.height ?? 1.0,
            twoLinePartial.overlayNormalizedBox.height * 0.75,
            "Trimmed multi-line typewriter block must shrink box height to avoid covering untranslated line 2"
        )

        // 6. Overlay opaque masking (alpha == 1.0 when backdropOpacity >= 0.75), menu cursor margin
        //    precedence (wide menu option keeps compact padX), and readable 1-line dialogue height (>= 30pt).
        await MainActor.run {
            let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 932, height: 430))
            let menuOpt = RBTranslatedTextBlock(
                stableID: "m1",
                sourceText: "New Game",
                translatedText: "Nouveau jeu",
                targetLanguage: "fr",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.36, y: 0.26, width: 0.22, height: 0.044),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false,
                menuGroupID: "s0_vmenu_0"
            )
            let singleDlg = RBTranslatedTextBlock(
                stableID: "d1",
                sourceText: "Cecil: Your Majesty!",
                translatedText: "Cecil : Votre Majesté !",
                targetLanguage: "fr",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.08, y: 0.12, width: 0.42, height: 0.032),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false
            )
            let menuFrame = RBTranslationOverlayView.computeOverlayFrame(for: menuOpt, in: overlay.bounds)
            let rawMenuW = 0.22 * 932.0
            XCTAssertLessThanOrEqual(menuFrame.width - rawMenuW, 15.0, "Discrete menu option must use compact padX to avoid covering hand cursor")
            let dlgFrame = RBTranslationOverlayView.computeOverlayFrame(for: singleDlg, in: overlay.bounds)
            XCTAssertGreaterThanOrEqual(dlgFrame.height, 30.0, "Standalone 1-line dialogue must have readable vertical room >= 30pt")

            var pref = RBTranslationSettings.defaultSettings
            pref.enabled = true
            pref.backdropOpacity = 0.94
            overlay.update(blocks: [singleDlg], settings: pref)
            overlay.layoutIfNeeded()
            let solidAlpha = overlay.subviews.first(where: { !$0.isHidden && $0.backgroundColor != nil })?.backgroundColor?.cgColor.alpha ?? 0.0
            XCTAssertEqual(solidAlpha, 1.0, accuracy: 0.001, "Standard opaque preference must mask white pixel text 100% cleanly")
        }

        // 7. Dark RPG dialogue box dismissed over textured stone wall (low mortar shadows keeping minLuma low
        //    while mean luma rises) OR replaced in-place with new white lines evicts stale overlay immediately.
        func renderTexturedThroneFrame(dialogueLines: [String]?) -> CGImage {
            let size = CGSize(width: 720, height: 480)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                // Textured bright stone bricks with dark mortar lines (minLuma stays ~15, mean ~145).
                UIColor(red: 0.72, green: 0.70, blue: 0.66, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                UIColor(red: 0.06, green: 0.06, blue: 0.08, alpha: 1.0).setFill()
                for y in stride(from: 0, to: 480, by: 24) {
                    ctx.fill(CGRect(x: 0, y: y, width: 720, height: 3))
                }
                guard let dialogueLines else { return }
                UIColor(red: 0.02, green: 0.04, blue: 0.36, alpha: 1.0).setFill()
                ctx.fill(CGRect(x: 24, y: 24, width: 672, height: 148))
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: UIColor.white,
                ]
                for (i, line) in dialogueLines.enumerated() {
                    (line as NSString).draw(at: CGPoint(x: 42, y: 40 + CGFloat(i) * 38), withAttributes: attrs)
                }
            }.cgImage!
        }

        let mock = MockGameTranslator(prefix: "[FR] ")
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"
        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: mock,
            cache: RBTranslationCache(useDiskPersistence: false),
            metrics: RBTranslationMetricsJournal(engineId: "beetle_metal", logURL: makeTempURL("seg23_evict.log")),
            outsideRescanIntervalSeconds: 0.30,
            maxMotionWaitSeconds: 2.20,
            requiredSettleQuietSeconds: 0.16
        )

        let p1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderTexturedThroneFrame(dialogueLines: ["Cecil: Your Majesty!"]),
                screens: [.fullScreen],
                capturedAtUptime: 1.0,
                forceRefresh: false,
                visualProfile: .textured3D
            )
        )
        let settledOneLine: [RBTranslatedTextBlock]
        if let p1 {
            settledOneLine = p1
        } else {
            settledOneLine = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: renderTexturedThroneFrame(dialogueLines: ["Cecil: Your Majesty!"]),
                    screens: [.fullScreen],
                    capturedAtUptime: 1.25,
                    forceRefresh: false,
                    visualProfile: .textured3D
                )
            ) ?? []
        }
        XCTAssertEqual(settledOneLine.count, 1)

        // Closing the 1-line blue dialogue box over textured stone + dark mortar MUST evict immediately.
        let closedOverStone = await worker.processSingleFrame(
            RBTranslationCapturedFrame(
                cgImage: renderTexturedThroneFrame(dialogueLines: nil),
                screens: [.fullScreen],
                capturedAtUptime: 1.50,
                forceRefresh: false,
                visualProfile: .textured3D
            )
        )
        XCTAssertNotNil(closedOverStone)
        XCTAssertTrue(closedOverStone?.isEmpty ?? false, "Closing dark RPG box over textured stone with dark mortar must evict immediately")
    }

    func testSegment24RetroProperNounsIdiomsGroupingAndInstantOverlay() async {
        let full = CGRect(x: 0, y: 0, width: 1, height: 1)

        // 1. Session TitleCase proper-noun extraction + single-glyph retro OCR healing (`Earon` -> `Baron`, `Saigan:` -> `Baigan:`).
        let extractedBaron = RBTranslationTextGrouper.extractSessionTitleCaseProperNouns(
            from: "Crew: Captain, we will arrive at Baron shortly."
        )
        XCTAssertTrue(extractedBaron.contains("Baron"))
        XCTAssertFalse(extractedBaron.contains("Crew"))
        XCTAssertFalse(extractedBaron.contains("Captain"))

        let extractedCastle = RBTranslationTextGrouper.extractSessionTitleCaseProperNouns(
            from: "Baigan: Ah, the Crystal is now ours, yes?\nCecil: The Mysidians put up no resistance."
        )
        XCTAssertTrue(extractedCastle.contains("Baigan"))
        XCTAssertTrue(extractedCastle.contains("Cecil"))
        XCTAssertTrue(extractedCastle.contains("Mysidians"))
        XCTAssertFalse(extractedCastle.contains("Crystal"))

        let repairedProperNouns = await MainActor.run {
            RBTranslationVisionEngine.repairSessionProperNounsOnMain(
                [
                    "For Earon to prosper, we need the Crystals.",
                    "Saigan: Your Majesty, I'm afraid Cecil can no longer be trusted.",
                    "For Earth to prosper, we need peace.",
                    "Sora: Wait for me!",
                ],
                knownProperNouns: ["Baron", "Baigan", "Cecil", "Bora"],
                languageCode: "en"
            )
        }
        XCTAssertEqual(repairedProperNouns[0], "For Baron to prosper, we need the Crystals.")
        XCTAssertEqual(repairedProperNouns[1], "Baigan: Your Majesty, I'm afraid Cecil can no longer be trusted.")
        XCTAssertEqual(repairedProperNouns[2], "For Earth to prosper, we need peace.", "Real English dictionary words must never be rewritten")
        XCTAssertEqual(repairedProperNouns[3], "Sora: Wait for me!", "Short 4-letter initial-letter names must never collide across characters")

        // 2. Retro pixel-font possessive-honorific repair (`Tour Majesty` -> `Your Majesty`).
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroHonorificPossessiveArtifacts("Cecil: Tour Majesty, forgive me, but what do you intend?"),
            "Cecil: Your Majesty, forgive me, but what do you intend?"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.normalizeForTranslation("Cecil: Tour Majesty, forgive me."),
            "Cecil: Your Majesty, forgive me."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.repairRetroHonorificPossessiveArtifacts("Take a tour of the castle."),
            "Take a tour of the castle."
        )

        // 3. Standalone single-word confusable menu OCR recovery (`Memo` misread as `Meno` / `Merno` -> `Mémo`).
        let menuCtx = RBTranslationGlossary.Context(
            gameId: "SCES-03840",
            gameTitle: "Final Fantasy IV",
            isMenuOrShortLabel: true,
            screenSiblingTexts: ["New Game", "Meno", "Slot 1", "Slot 2", "Save Info"]
        )
        let fuzzyMemoResults: [String?] = await MainActor.run {
            [
                RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(text: "Meno", sourceLanguage: "en", targetLanguage: "fr", context: menuCtx),
                RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(text: "Merno", sourceLanguage: "en", targetLanguage: "fr", context: menuCtx),
                RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(text: "Menu", sourceLanguage: "en", targetLanguage: "fr", context: menuCtx),
                RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(text: "More", sourceLanguage: "en", targetLanguage: "fr", context: menuCtx),
                RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(text: "Lead", sourceLanguage: "en", targetLanguage: "fr", context: menuCtx),
            ]
        }
        XCTAssertEqual(fuzzyMemoResults[0], "Mémo")
        XCTAssertEqual(fuzzyMemoResults[1], "Mémo")
        XCTAssertNil(fuzzyMemoResults[2], "Valid English word 'Menu' must not fuzzy-match 'Memo'")
        XCTAssertNil(fuzzyMemoResults[3], "Valid English word 'More' must not fuzzy-match")
        XCTAssertNil(fuzzyMemoResults[4], "Valid English word 'Lead' must not fuzzy-match 'Load'")

        // 4. Natural EN -> FR gaming idioms & consistent RPG role speaker tags.
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "Crew: Monsters incoming!",
                translated: "Équipage : Monstres à venir !",
                targetLanguage: "fr"
            ),
            "Équipage : Monstres en approche !"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "Crew: More incoming!",
                translated: "Équipage : Plus d'entrée !",
                targetLanguage: "fr"
            ),
            "Équipage : D'autres en approche !"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "Incoming!",
                translated: "À venir !",
                targetLanguage: "fr"
            ),
            "En approche !"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "Check your incoming messages.",
                translated: "Vérifiez vos messages entrants.",
                targetLanguage: "fr"
            ),
            "Vérifiez vos messages entrants."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "King: So this is the Crystal. What splendor... Dismissed, Cecil.",
                translated: "King : C'est donc le cristal. Quelle splendeur... Mis au revoir, Cecil.",
                targetLanguage: "fr"
            ),
            "Roi : C'est donc le cristal. Quelle splendeur... Vous pouvez disposer, Cecil."
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "King: Dismissed!",
                translated: "King : Mis au revoir !",
                targetLanguage: "fr"
            ),
            "Roi : Rompez !"
        )
        XCTAssertEqual(
            RBTranslationTextGrouper.polishTranslatedTypography(
                source: "King: And you? You question my command?",
                translated: "King : Et vous ? Vous remettez en question mon ordre ?",
                targetLanguage: "fr"
            ),
            "Roi : Et vous ? Vous remettez en question mon ordre ?"
        )

        // 5. Wide retro bitmap leading (gap/height ~ 1.60 on no-descender lines) must keep all 4 lines unified.
        let wideLeadingDialogue: [RBRecognizedLine] = [
            RBRecognizedLine(text: "As soldiers of the", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.129, width: 0.44, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Royal Air Force,", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.202, width: 0.40, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "we must achieve this by", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.274, width: 0.56, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "any means necessary.", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.351, width: 0.52, height: 0.028), screenIndex: 0, screenOutputRect: full),
        ]
        let unifiedFourLine = RBTranslationTextGrouper.group(lines: wideLeadingDialogue)
        XCTAssertEqual(unifiedFourLine.count, 1, "Wrapped retro dialogue with wide leading must never split line 1 into a tiny separate bubble")
        XCTAssertEqual(unifiedFourLine.first?.text, "As soldiers of the Royal Air Force, we must achieve this by any means necessary.")

        // 6. No-ascender wrapped lowercase line (`no resistance.`) must never insert a bogus `\n\n` paragraph break.
        let castleDialogue: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Baigan: Ah, the Crystal is", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.09, y: 0.120, width: 0.63, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "now ours, yes?", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.184, width: 0.38, height: 0.034), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Cecil: The Mysidians put up", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.09, y: 0.244, width: 0.64, height: 0.036), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "no resistance.", confidence: 0.96, screenNormalizedBox: CGRect(x: 0.10, y: 0.328, width: 0.36, height: 0.024), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedCastle = RBTranslationTextGrouper.group(lines: castleDialogue)
        XCTAssertEqual(groupedCastle.count, 1)
        XCTAssertEqual(groupedCastle[0].segments.count, 2)
        XCTAssertEqual(groupedCastle[0].segments[0].text, "Baigan: Ah, the Crystal is now ours, yes?")
        XCTAssertEqual(groupedCastle[0].segments[1].text, "Cecil: The Mysidians put up no resistance.")

        // 7. 2nd speaker line (`Cecil: Dammit!`), fuzzy colon recovery, and multi-speaker truncation rejection.
        XCTAssertEqual(RBTranslationTextGrouper.normalizeColloquialInterjections("Cecil: Dammit!"), "Cecil: Damn it!")
        let dammitDiag = await MainActor.run {
            RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                texts: ["Cecil: Dammit!"],
                languageCode: "en",
                visualProfile: .retroPixel2D
            ).first ?? .clean
        }
        XCTAssertFalse(dammitDiag.hasSevereCorruption)
        XCTAssertEqual(dammitDiag.misspelledWords, 0)

        let fuzzySecondSpeaker: [RBRecognizedLine] = [
            RBRecognizedLine(text: "Crew: More incoming!", confidence: 0.95, screenNormalizedBox: CGRect(x: 0.09, y: 0.129, width: 0.48, height: 0.028), screenIndex: 0, screenOutputRect: full),
            RBRecognizedLine(text: "Cecil; Dammit!", confidence: 0.94, screenNormalizedBox: CGRect(x: 0.09, y: 0.202, width: 0.33, height: 0.028), screenIndex: 0, screenOutputRect: full),
        ]
        let groupedTwoSpeakers = RBTranslationTextGrouper.group(lines: fuzzySecondSpeaker)
        XCTAssertEqual(groupedTwoSpeakers.count, 1)
        XCTAssertEqual(groupedTwoSpeakers[0].segments.count, 2, "Second speaker line with OCR colon-as-semicolon must stay a distinct segment")
        XCTAssertEqual(groupedTwoSpeakers[0].segments[1].text, "Cecil; Damn it!")

        XCTAssertFalse(
            RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                source: "Crew: More incoming! Cecil: Dammit!",
                translated: "Équipage : Plus d'entrée !",
                sourceLanguage: "en",
                targetLanguage: "fr"
            ),
            "Half-swallowed multi-speaker translation dropping the 2nd speaker must be rejected"
        )

        // 8. Instant opaque overlay appearance & instant removal (zero double-text alpha ghosting).
        await MainActor.run {
            let overlay = RBTranslationOverlayView(frame: CGRect(x: 0, y: 0, width: 874, height: 402))
            let dlg = RBTranslatedTextBlock(
                stableID: "seg24_dlg",
                sourceText: "Cecil: Your Majesty!",
                translatedText: "Cecil : Votre Majesté !",
                targetLanguage: "fr",
                isRightToLeft: false,
                overlayNormalizedBox: CGRect(x: 0.09, y: 0.12, width: 0.42, height: 0.04),
                screenIndex: 0,
                screenOutputRect: full,
                lineCount: 1,
                fromCache: false
            )
            var pref = RBTranslationSettings.defaultSettings
            pref.enabled = true
            pref.displayStyle = .overlay
            pref.backdropOpacity = 0.94
            overlay.update(blocks: [dlg], settings: pref)
            let activeBubbles = overlay.subviews.filter { !$0.isHidden && $0.backgroundColor != nil }
            XCTAssertEqual(activeBubbles.count, 1)
            XCTAssertEqual(activeBubbles[0].alpha, 1.0, accuracy: 0.001, "Opaque overlay bubbles must appear at full alpha immediately to avoid double-text bleed")

            overlay.update(blocks: [], settings: pref)
            let remainingBubbles = overlay.subviews.filter { !$0.isHidden && $0.backgroundColor != nil }
            XCTAssertEqual(remainingBubbles.count, 0, "Dismissed overlay bubbles must detach immediately without leaving a semi-transparent ghost")
        }
    }
}
