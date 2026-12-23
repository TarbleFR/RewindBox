import CoreGraphics
import Foundation
import UIKit
import XCTest
@testable import RewindTranslation

private final class GoldenMockTranslator: RBTextTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var _batchCalls: Int = 0
    private var _receivedTexts: [String] = []
    private let prefix: String

    init(prefix: String = "[FR] ") {
        self.prefix = prefix
    }

    var batchCalls: Int {
        lock.withLock { _batchCalls }
    }

    var receivedTexts: [String] {
        lock.withLock { _receivedTexts }
    }

    func translateBatch(
        _ items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        lock.withLock {
            _batchCalls += 1
            for item in items {
                _receivedTexts.append(item.text)
            }
        }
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

final class RBTranslationGoldenSignaturesTests: XCTestCase {
    private func makeTempURL(_ filename: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RewindTranslationGoldenTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(filename)
    }

    private func decodePacked32x32Signature(_ base64: String) -> RBTranslationChangeDetector.Signature {
        guard let data = Data(base64Encoded: base64), data.count == 32 * 32 * 3 else {
            XCTFail("Invalid packed 32x32 golden signature fixture")
            return RBTranslationChangeDetector.Signature(grid: [], gridWidth: 32, gridHeight: 32)
        }
        let n = 32 * 32
        let bytes = [UInt8](data)
        return RBTranslationChangeDetector.Signature(
            grid: Array(bytes[0..<n]),
            peakGrid: Array(bytes[n..<(2 * n)]),
            minGrid: Array(bytes[(2 * n)..<(3 * n)]),
            gridWidth: 32,
            gridHeight: 32
        )
    }

    // MARK: - 1. Versioned SQLite Cache Auto-Invalidation

    func testCachePipelineVersionAutoPurgesOlderVersionEntriesWithoutTouchingSettings() async {
        let dbURL = makeTempURL("versioned_cache.sqlite3")
        let settingsURL = makeTempURL("settings.json")

        let settingsStore = RBTranslationSettingsStore(fileURL: settingsURL)
        var userPrefs = RBTranslationSettings.defaultSettings
        userPrefs.enabled = true
        userPrefs.targetLanguage = "fr"
        settingsStore.saveSettings(userPrefs, forGameId: "ff4_ps1")

        // Simulate older IPA ("v1") caching a stale mistranslation ("Earon").
        let legacyCache = RBTranslationCache(
            databaseURL: dbURL,
            maxMemoryEntries: 64,
            maxDiskEntries: 256,
            pipelineVersion: "v1"
        )
        await legacyCache.store(
            sourceLanguage: "en",
            targetLanguage: "fr",
            sourceText: "Crew: Captain, we'll be arriving at Baron soon.",
            translatedText: "Équipage : Capitaine, nous arriverons bientôt à Earon."
        )
        let v1Hit = await legacyCache.lookup(
            sourceLanguage: "en",
            targetLanguage: "fr",
            text: "Crew: Captain, we'll be arriving at Baron soon."
        )
        XCTAssertEqual(v1Hit, "Équipage : Capitaine, nous arriverons bientôt à Earon.")

        // Reopen with upgraded pipeline version ("v2"): stale v1 rows must purge automatically.
        let upgradedCache = RBTranslationCache(
            databaseURL: dbURL,
            maxMemoryEntries: 64,
            maxDiskEntries: 256,
            pipelineVersion: "v2"
        )
        let didPurge = await upgradedCache.purgedLegacyVersionOnOpen()
        XCTAssertTrue(didPurge, "Upgrading pipelineVersion must automatically purge stale SQLite rows")
        let staleLookup = await upgradedCache.lookup(
            sourceLanguage: "en",
            targetLanguage: "fr",
            text: "Crew: Captain, we'll be arriving at Baron soon."
        )
        XCTAssertNil(staleLookup, "Stale v1 translation must never replay after a pipeline upgrade")

        // Fresh v2 translation persists across same-version reopens without purging.
        await upgradedCache.store(
            sourceLanguage: "en",
            targetLanguage: "fr",
            sourceText: "Crew: Captain, we'll be arriving at Baron soon.",
            translatedText: "Équipage : Capitaine, nous arriverons bientôt à Baron."
        )
        let reopenedV2 = RBTranslationCache(
            databaseURL: dbURL,
            maxMemoryEntries: 64,
            maxDiskEntries: 256,
            pipelineVersion: "v2"
        )
        let purgedSameVersion = await reopenedV2.purgedLegacyVersionOnOpen()
        XCTAssertFalse(purgedSameVersion, "Same pipelineVersion reopen must keep cached translations")
        let freshHit = await reopenedV2.lookup(
            sourceLanguage: "en",
            targetLanguage: "fr",
            text: "Crew: Captain, we'll be arriving at Baron soon."
        )
        XCTAssertEqual(freshHit, "Équipage : Capitaine, nous arriverons bientôt à Baron.")

        // User preferences in settings.json remain completely untouched.
        let reloadedSettings = RBTranslationSettingsStore(fileURL: settingsURL)
        XCTAssertEqual(reloadedSettings.settings(forGameId: "ff4_ps1"), userPrefs)
    }

    // MARK: - 2. Per-Game Auto-Learned Tool Profile & Proper-Noun Store

    func testGameProfileStoreIsolatesPanelKindsAndPersistsProperNounsAcrossReloads() {
        let profileURL = makeTempURL("profiles.json")
        let store = RBTranslationGameProfileStore(fileURL: profileURL)

        // Harvest Moon learns translucentLightPanel + "Thomas".
        XCTAssertEqual(
            store.recordObservedPanelKind(.translucentLightPanel, forGameScope: "harvest_moon_fomt"),
            .unknown,
            "A single stray observation must not prematurely lock the game's dominant panel profile"
        )
        XCTAssertEqual(
            store.recordObservedPanelKind(.translucentLightPanel, forGameScope: "harvest_moon_fomt"),
            .translucentLightPanel,
            "Two consistent observations must promote the dominant panel profile automatically"
        )
        store.recordConfirmedProperNouns(titleCase: ["Thomas"], forGameScope: "harvest_moon_fomt")

        // FF4 independently learns opaqueDarkPanel + "Baron", "Cecil", "Kain" and rejects 1-char OCR typo "Earon".
        store.recordObservedPanelKind(.opaqueDarkPanel, forGameScope: "final_fantasy_iv")
        store.recordObservedPanelKind(.opaqueDarkPanel, forGameScope: "final_fantasy_iv")
        store.recordConfirmedProperNouns(
            titleCase: ["Baron", "Cecil", "Kain", "Earon"],
            allCaps: ["BARON", "MYSIDIA"],
            forGameScope: "final_fantasy_iv"
        )

        // Reload from disk and verify strict isolation between games.
        let reloaded = RBTranslationGameProfileStore(fileURL: profileURL)
        let hmProfile = reloaded.profile(forGameScope: "harvest_moon_fomt")
        XCTAssertEqual(hmProfile.dominantPanelKind, .translucentLightPanel)
        XCTAssertEqual(hmProfile.confirmedProperNouns, ["Thomas"])

        let ff4Profile = reloaded.profile(forGameScope: "final_fantasy_iv")
        XCTAssertEqual(ff4Profile.dominantPanelKind, .opaqueDarkPanel)
        XCTAssertTrue(ff4Profile.confirmedProperNounsSet.contains("Baron"))
        XCTAssertTrue(ff4Profile.confirmedProperNounsSet.contains("Cecil"))
        XCTAssertTrue(ff4Profile.confirmedProperNounsSet.contains("Kain"))
        XCTAssertFalse(
            ff4Profile.confirmedProperNounsSet.contains("Earon"),
            "1-char confusable OCR typo ('Earon') must not pollute confirmed proper nouns once 'Baron' is learned"
        )
        XCTAssertEqual(ff4Profile.protectedAllCapsNamesSet, ["BARON", "MYSIDIA"])

        // Clearing one game's profile leaves other games intact.
        reloaded.clearProfile(forGameScope: "final_fantasy_iv")
        XCTAssertEqual(reloaded.profile(forGameScope: "final_fantasy_iv"), .empty)
        XCTAssertEqual(reloaded.profile(forGameScope: "harvest_moon_fomt").dominantPanelKind, .translucentLightPanel)
    }

    // MARK: - 3. Real iPhone 16 Pro Max Golden 32x32 Signatures (Harvest Moon Seg 25 vs FF4 Seg 25)

    func testRealGoldenSignaturesHarvestMoonTranslucentLightBoxVsFF4OpaqueDarkPanel() {
        let hmWhat1 = decodePacked32x32Signature(Self.goldenHarvestMoonWhat1Base64)
        let hmWhat4 = decodePacked32x32Signature(Self.goldenHarvestMoonWhat4Base64)
        let hmHey = decodePacked32x32Signature(Self.goldenHarvestMoonHeyBase64)
        let ff4Dlg1 = decodePacked32x32Signature(Self.goldenFF4Dlg1Base64)
        let ff4Dlg2 = decodePacked32x32Signature(Self.goldenFF4Dlg2Base64)

        let hmROI = CGRect(x: 0.05, y: 0.65, width: 0.56, height: 0.14)
        let hmAdvanceROI = CGRect(x: 0.05, y: 0.65, width: 0.56, height: 0.25)
        let ff4ROI = CGRect(x: 0.06, y: 0.08, width: 0.88, height: 0.30)

        // 1. Harvest Moon GBA translucent beige dialogue box classifies as `.translucentLightPanel`.
        XCTAssertEqual(
            RBTranslationChangeDetector.classifyPanelKind(in: hmWhat1, normalizedBox: hmROI),
            .translucentLightPanel
        )
        // Reproduce the exact IPA 951 regression condition: background sprite animation behind the
        // static "What? You knew him?" translucent box pushes standard meanDiff above FF4's eviction thresholds.
        let stdShift = RBTranslationChangeDetector.measureROIChange(
            previous: hmWhat1,
            current: hmWhat4,
            normalizedBox: hmROI
        )
        XCTAssertGreaterThanOrEqual(
            stdShift.meanDiff,
            7.0,
            "Real Harvest Moon translucent background animation exceeds standard FF4 meanDiff thresholds"
        )
        // Isolated translucent light-panel policy stays LOCKED on dark-ink stability!
        let lightPolicy = RBTranslationPanelPolicy.policy(for: .translucentLightPanel)
        let staticInk = RBTranslationChangeDetector.measureDarkInkChange(
            previous: hmWhat1,
            current: hmWhat4,
            normalizedBox: hmROI
        )
        XCTAssertLessThan(staticInk.inkMeanDiff, lightPolicy.darkInkChangeMeanThreshold)
        XCTAssertFalse(
            RBTranslationChangeDetector.hasDarkInkChanged(
                previous: hmWhat1,
                current: hmWhat4,
                normalizedBox: hmROI,
                policy: lightPolicy
            ),
            "Static Harvest Moon dialogue must NEVER unlock or evict when only the translucent background moves"
        )

        // Real Harvest Moon dialogue page advance ("Hey! The owner..." -> "What? You knew him?") fires cleanly.
        let advanceInk = RBTranslationChangeDetector.measureDarkInkChange(
            previous: hmHey,
            current: hmWhat1,
            normalizedBox: hmAdvanceROI
        )
        XCTAssertGreaterThanOrEqual(advanceInk.inkMeanDiff, lightPolicy.darkInkChangeMeanThreshold)
        XCTAssertTrue(
            RBTranslationChangeDetector.hasDarkInkChanged(
                previous: hmHey,
                current: hmWhat1,
                normalizedBox: hmAdvanceROI,
                policy: lightPolicy
            ),
            "Advancing Harvest Moon dialogue must immediately trigger dark-ink change"
        )

        // Closing a light dialogue box over bright grass (ink vanished) OR dark indoor floor (backdrop vanished)
        // must immediately report change so no ghost lingers.
        let n = 32 * 32
        let brightGrassClose = RBTranslationChangeDetector.Signature(
            grid: [UInt8](repeating: 185, count: n),
            peakGrid: [UInt8](repeating: 205, count: n),
            minGrid: [UInt8](repeating: 165, count: n),
            gridWidth: 32,
            gridHeight: 32
        )
        let brightDismiss = RBTranslationChangeDetector.measureDarkInkChange(
            previous: hmWhat1,
            current: brightGrassClose,
            normalizedBox: hmROI
        )
        XCTAssertTrue(brightDismiss.inkVanished)
        XCTAssertTrue(
            RBTranslationChangeDetector.hasDarkInkChanged(
                previous: hmWhat1,
                current: brightGrassClose,
                normalizedBox: hmROI,
                policy: lightPolicy
            )
        )

        let darkIndoorClose = RBTranslationChangeDetector.Signature(
            grid: [UInt8](repeating: 45, count: n),
            peakGrid: [UInt8](repeating: 65, count: n),
            minGrid: [UInt8](repeating: 25, count: n),
            gridWidth: 32,
            gridHeight: 32
        )
        let darkDismiss = RBTranslationChangeDetector.measureDarkInkChange(
            previous: hmWhat1,
            current: darkIndoorClose,
            normalizedBox: hmROI
        )
        XCTAssertTrue(darkDismiss.backdropVanished)
        XCTAssertTrue(
            RBTranslationChangeDetector.hasDarkInkChanged(
                previous: hmWhat1,
                current: darkIndoorClose,
                normalizedBox: hmROI,
                policy: lightPolicy
            )
        )

        // 2. FF4 PS1 opaque dark blue dialogue box classifies as `.opaqueDarkPanel` and preserves fast ghost eviction.
        XCTAssertEqual(
            RBTranslationChangeDetector.classifyPanelKind(in: ff4Dlg1, normalizedBox: ff4ROI),
            .opaqueDarkPanel
        )
        let darkPolicy = RBTranslationPanelPolicy.policy(for: .opaqueDarkPanel)
        let ff4Advance = RBTranslationChangeDetector.measureROIChange(
            previous: ff4Dlg1,
            current: ff4Dlg2,
            normalizedBox: ff4ROI
        )
        XCTAssertGreaterThanOrEqual(ff4Advance.meanDiff, darkPolicy.phaseBReplaceMeanDiff)
        XCTAssertGreaterThanOrEqual(
            Double(ff4Advance.changedCells) / Double(max(1, ff4Advance.sampleCount)),
            darkPolicy.phaseBReplaceChangedFraction
        )
    }

    // MARK: - 4. End-to-End Pipeline Stability on Animated Translucent Light Panel

    func testPipelineWorkerTranslucentLightBoxSurvivesAnimatedBackgroundAndEvictsOnChange() async {
        func renderTranslucentLightDialogue(
            text: String?,
            bgPhase: Int
        ) -> CGImage {
            let size = CGSize(width: 640, height: 360)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            fmt.opaque = true
            return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
                // Steady bright green farm backdrop (matching Harvest Moon GBA overworld) so global
                // meanDiff stays well below majorSceneCut (18.0) while localized sprite/grass movement
                // shifts pixels behind the translucent dialogue box (local ROI stdMean ~7..10).
                UIColor(red: 0.42, green: 0.80, blue: 0.16, alpha: 1.0).setFill()
                ctx.fill(CGRect(origin: .zero, size: size))

                // Moving animated farm patches / sprites passing behind the translucent box region.
                let patchColor = UIColor(red: 0.90, green: 0.96, blue: 0.45, alpha: 1.0)
                patchColor.setFill()
                let offsetX = CGFloat((bgPhase * 68) % 180)
                for col in 0..<3 {
                    ctx.fill(CGRect(x: 40 + offsetX + CGFloat(col * 170), y: 220, width: 70, height: 112))
                }

                if let text {
                    // Semi-transparent pastel cream dialogue box (Harvest Moon style).
                    let boxRect = CGRect(x: 24, y: 224, width: 592, height: 108)
                    UIColor(red: 0.92, green: 0.95, blue: 0.62, alpha: 0.72).setFill()
                    ctx.fill(boxRect)

                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                        .foregroundColor: UIColor.black,
                    ]
                    (text as NSString).draw(at: CGPoint(x: 42, y: 256), withAttributes: attrs)
                }
            }.cgImage!
        }

        let translator = GoldenMockTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let profileStore = RBTranslationGameProfileStore(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "libretro", logURL: makeTempURL("hm_light_panel.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: translator,
            cache: cache,
            profileStore: profileStore,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.5,
            maxMotionWaitSeconds: 0.8,
            gameId: "gba/Harvest Moon - Friends of Mineral Town",
            gameTitle: "Harvest Moon"
        )

        // Frame 1: Initial dialogue appears and locks as `.translucentLightPanel`.
        let f1 = renderTranslucentLightDialogue(text: "What? You knew him?", bgPhase: 0)
        let r1 = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: f1, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertEqual(r1?.count, 1)
        XCTAssertTrue(r1?.first?.translatedText.contains("What? You knew him?") == true)
        let initialBatchCalls = translator.batchCalls
        XCTAssertEqual(initialBatchCalls, 1)

        // Frames 2..4: Background shifts heavily behind the translucent box while ink stays static.
        // The locked overlay MUST NEVER be wiped (`[]`) or re-translated.
        for step in 1...3 {
            let animatedFrame = renderTranslucentLightDialogue(text: "What? You knew him?", bgPhase: step)
            let outcome = await worker.processSingleFrame(
                RBTranslationCapturedFrame(
                    cgImage: animatedFrame,
                    screens: [.fullScreen],
                    capturedAtUptime: 1.0 + Double(step) * 0.6,
                    forceRefresh: false
                )
            )
            if let emitted = outcome {
                XCTAssertEqual(
                    emitted.count,
                    1,
                    "Translucent light-box dialogue must NEVER vanish when only background animation shifts behind it"
                )
                XCTAssertTrue(emitted[0].translatedText.contains("What? You knew him?"))
            }
        }
        XCTAssertEqual(translator.batchCalls, initialBatchCalls, "Static translucent light box must incur zero re-translation churn")

        // Frame 5..6: Dialogue genuinely changes -> must update cleanly.
        let changedFrame = renderTranslucentLightDialogue(text: "The mayor wants to talk.", bgPhase: 0)
        var updatedOutcome = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: changedFrame, screens: [.fullScreen], capturedAtUptime: 4.0, forceRefresh: false)
        )
        if updatedOutcome == nil || updatedOutcome?.first?.translatedText.contains("mayor") != true {
            updatedOutcome = await worker.processSingleFrame(
                RBTranslationCapturedFrame(cgImage: changedFrame, screens: [.fullScreen], capturedAtUptime: 4.5, forceRefresh: false)
            )
        }
        if updatedOutcome == nil || updatedOutcome?.first?.translatedText.contains("mayor") != true {
            updatedOutcome = await worker.processSingleFrame(
                RBTranslationCapturedFrame(cgImage: changedFrame, screens: [.fullScreen], capturedAtUptime: 5.0, forceRefresh: false)
            )
        }
        XCTAssertEqual(updatedOutcome?.count, 1)
        XCTAssertTrue(updatedOutcome?.first?.translatedText.contains("mayor") == true)

        // Frame 7: Light box closes completely -> must evict overlay immediately (no ghost).
        let closedFrame = renderTranslucentLightDialogue(text: nil, bgPhase: 0)
        let closedOutcome = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: closedFrame, screens: [.fullScreen], capturedAtUptime: 6.0, forceRefresh: false)
        )
        XCTAssertEqual(closedOutcome?.count, 0, "Dismissed translucent light box must evict its overlay immediately")
    }

    // MARK: - 5. Preloaded Per-Game Proper Nouns Self-Heal Line 1 Across Restart

    func testPreloadedPerGameProperNounsSelfHealLineOneMisreadAcrossRestart() async {
        let profileURL = makeTempURL("ff4_profiles.json")
        let scope = RBTranslationGlossary.gameScopeKey(gameId: "ps1/FF4", gameTitle: "Final Fantasy IV")

        // Session 1 learned "Baron" and persisted it automatically in background.
        let session1Store = RBTranslationGameProfileStore(fileURL: profileURL)
        session1Store.recordConfirmedProperNouns(titleCase: ["Baron"], forGameScope: scope)

        // Session 2 starts fresh with an empty translation cache and reloaded profile store.
        let session2Store = RBTranslationGameProfileStore(fileURL: profileURL)
        let translator = GoldenMockTranslator(prefix: "[FR] ")
        let cache = RBTranslationCache(useDiskPersistence: false)
        let metrics = RBTranslationMetricsJournal(engineId: "beetle_metal", logURL: makeTempURL("ff4_restart.log"))
        var settings = RBTranslationSettings.defaultSettings
        settings.enabled = true
        settings.sourceLanguage = "en"
        settings.targetLanguage = "fr"

        let worker = RBTranslationPipelineWorker(
            settings: settings,
            translator: translator,
            cache: cache,
            profileStore: session2Store,
            metrics: metrics,
            outsideRescanIntervalSeconds: 0.5,
            maxMotionWaitSeconds: 0.0,
            gameId: "ps1/FF4",
            gameTitle: "Final Fantasy IV"
        )

        // Render line 1 with the exact real FF4 pixel-font misread ("Earon" instead of "Baron").
        let size = CGSize(width: 720, height: 360)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        fmt.opaque = true
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor(red: 0.03, green: 0.05, blue: 0.30, alpha: 1.0).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            ("Crew: We will arrive at Earon soon." as NSString).draw(at: CGPoint(x: 36, y: 120), withAttributes: attrs)
        }.cgImage!

        let blocks = await worker.processSingleFrame(
            RBTranslationCapturedFrame(cgImage: img, screens: [.fullScreen], capturedAtUptime: 1.0, forceRefresh: true)
        )
        XCTAssertEqual(blocks?.count, 1)
        XCTAssertTrue(
            blocks?.first?.translatedText.contains("Baron") == true,
            "Preloaded per-game proper noun 'Baron' must self-heal 'Earon' on line 1 across restarts; got: \(blocks?.first?.translatedText ?? "nil")"
        )
        XCTAssertFalse(blocks?.first?.translatedText.contains("Earon") == true)
    }

    // MARK: - Packed Real 32x32 Luma/Peak/Min Signatures (Numeric Grids Only, Zero Artwork)

    private static let goldenHarvestMoonWhat1Base64 = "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"

    private static let goldenHarvestMoonWhat4Base64 = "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"

    private static let goldenHarvestMoonHeyBase64 = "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"

    private static let goldenFF4Dlg1Base64 = "AAAAAwMDAwMDBAQDAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAEDFis3ECoRHwYCAAAAAAAAAAAAAAAAAAAAAAAAAAAAM1wZCTQeRQUGBgIAAAAAAAAAAAAAAAAAAAAAAAAAAAAFBS9GGyUMOgYHAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADwYHBwcHBwcCAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAFVTQzMwYGKg0AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgoJycnHCorBgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABR0cHBwbHBwFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABcNBgYGBgYFBgUAAAAAAAAAAAAAAAAAAAAAAAAAAAAGE4tytFHISawGBgAAAAAAAAAAAAAAAAAAAAAAAAAAAKnfnxGIl6AGBggGAAAAAAAAAAAAAAAAAAAAAAAAAAAALiWmx3mTLY8GCAYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEEJCQkJCQkJBgAAAAABAAAAAAAAAAAAAAAAAAAAAAAACLJOS0oGCLNQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoKicnJ5eOMBMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoqKCgoQyooEQAAAAACAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAMAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQEAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABAwIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAECAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAAAAAAAAAgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACBQUFAwQEBQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEFBQcFBQYGAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQQFBQUFBgYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAwYGBgYGBgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAInJycnBQUFAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAicnJycGBSkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABgYGBgQFBQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    private static let goldenFF4Dlg2Base64 = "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AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAExITExMTExMTExMTExMTExMAAAAAAAAAAAAAAAAAAAASEhISEhISEhISEhISEhISEwAAAAAAAAAAAAAAAAAAABERERERERERERERERERERETAAAAAAAAAAAAAAAAAAAAERERERERERERERERERERERMAAAAAAAAAAAAAAAAAAAAREREREREREREREREREREREwAAAAAAAAAAAAAAAAAAABERERERERERERERERERERETAAAAAAAAAAAAAAAAAAAAEhERERERERERERERERERERMAAAAAAAAAAAAAAAAAAAAREhEPCAgICAgICAkQEA8SEQAAAAAAAAAAAAAAAAAAABESBwMFBwUEBAIHCgoSEhIRAAAAAAAAAAAAAAAAAAAAERISBgUIBQcIBQUKChISEhEAAAAAAAAAAAAAAAAAAAAREgYGBQUDBQUFCgoKEhISEQAAAAAAAAAAAAAAAAAAABESEhIFBQYFBQgKCQkSEhIRAAAAAAAAAAAAAAAAAAAAERISEgMoLAgFCAolERISEhEAAAAAAAAAAAAAAAAAAAAAAAAABScqCQkmBScAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABgYGBgYKCgAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAOTAQB+fgABAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAQEBAQEBAQEBAQEBAQEBAAAAAAAAAAAAAAAAAAAAEREREREREREREREREREREREAAAAAAAAAAAAAAAAAAAAREREREREREREREREREREREQAAAAAAAAAAAAAAAAAAABERERERERERERERERERERERAAAAAAAAAAAAAAAAAAAAEREREREREREREREREREREREAAAAAAAAAAAAAAAAAAAAREREREREREREREREREREREQAAAAAAAAAAAAAAAAAAAAwRERERERERERERERERERERAAAAAAAAAAAAAAAAAAAA"
}
