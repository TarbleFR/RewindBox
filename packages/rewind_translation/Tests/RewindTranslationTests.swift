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
}
