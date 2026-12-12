import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import NaturalLanguage
import Vision

/// On-device OCR engine built exclusively on Apple Vision (`VNRecognizeTextRequest`,
/// `VNImageRequestHandler`, `VNRecognizedText`, `VNRecognizedTextObservation`) and
/// Apple NaturalLanguage (`NLLanguageRecognizer`).
public struct RBTranslationVisionEngine: Sendable {
    public struct OCRResult: Sendable {
        public let lines: [RBRecognizedLine]
        public let detectedLanguage: String?
        public let elapsedMs: Double
    }

    private static let nonLatinGameCodes: Set<String> = ["ja", "zh-Hans", "zh-Hant", "ko", "ru", "ar", "uk", "th", "hi", "he"]
    private static let defaultAutoPriorityCodes: [String] = [
        "en", "ja", "zh-Hans", "zh-Hant", "ko", "fr", "de", "es", "it", "pt", "ru",
    ]

    public init() {}

    /// Dynamically queries the recognition languages supported by Apple Vision on this iOS device/version.
    public static func supportedRecognitionLanguages(accurate: Bool = true) -> [String] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = accurate ? .accurate : .fast
        if let languages = try? request.supportedRecognitionLanguages(), !languages.isEmpty {
            return languages
        }
        return ["en-US", "fr-FR", "ja-JP", "zh-Hans", "zh-Hant", "ko-KR", "de-DE", "es-ES", "it-IT", "pt-BR"]
    }

    /// Recognizes text inside a `CVPixelBuffer` across one or more normalized screen regions (e.g. DS/3DS dual screens).
    public func recognize(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false,
        targetLanguage: String = "fr",
        installedSourceLanguages: Set<String> = []
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
        var allLines: [RBRecognizedLine] = []

        for screen in activeScreens {
            let orientation = Self.cgImageOrientation(
                forRotationSteps: screen.rotationSteps,
                verticallyFlipped: verticallyFlipped
            )
            let handler = VNImageRequestHandler(
                cvPixelBuffer: pixelBuffer,
                orientation: orientation,
                options: [:]
            )
            let lines = performRecognition(
                handler: handler,
                screen: screen,
                preferredSourceLanguage: preferredSourceLanguage,
                useFastRecognition: useFastRecognition,
                targetLanguage: targetLanguage,
                installedSourceLanguages: installedSourceLanguages
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages
        )
        return OCRResult(lines: allLines, detectedLanguage: detected, elapsedMs: elapsedMs)
    }

    /// Recognizes text inside a `CGImage` across one or more normalized screen regions.
    public func recognize(
        cgImage: CGImage,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false,
        targetLanguage: String = "fr",
        installedSourceLanguages: Set<String> = []
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
        var allLines: [RBRecognizedLine] = []

        for screen in activeScreens {
            let orientation = Self.cgImageOrientation(
                forRotationSteps: screen.rotationSteps,
                verticallyFlipped: verticallyFlipped
            )
            let handler = VNImageRequestHandler(
                cgImage: cgImage,
                orientation: orientation,
                options: [:]
            )
            let lines = performRecognition(
                handler: handler,
                screen: screen,
                preferredSourceLanguage: preferredSourceLanguage,
                useFastRecognition: useFastRecognition,
                targetLanguage: targetLanguage,
                installedSourceLanguages: installedSourceLanguages
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages
        )
        return OCRResult(lines: allLines, detectedLanguage: detected, elapsedMs: elapsedMs)
    }

    private func performRecognition(
        handler: VNImageRequestHandler,
        screen: RBTranslationScreenRegion,
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        targetLanguage: String,
        installedSourceLanguages: Set<String>
    ) -> [RBRecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = useFastRecognition ? .fast : .accurate
        request.usesLanguageCorrection = !useFastRecognition
        request.minimumTextHeight = 0.010

        // Map top-left screen crop rect into Apple Vision's bottom-left regionOfInterest.
        let src = screen.sourceRect
        let visionROI = CGRect(
            x: src.origin.x,
            y: max(0.0, 1.0 - src.origin.y - src.size.height),
            width: src.size.width,
            height: src.size.height
        )
        request.regionOfInterest = visionROI

        configureRecognitionLanguages(
            on: request,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages
        )

        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        var lines: [RBRecognizedLine] = []
        lines.reserveCapacity(observations.count)
        for observation in observations {
            guard let candidate: VNRecognizedText = observation.topCandidates(1).first else {
                continue
            }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            // Vision observation boundingBox is normalized relative to `regionOfInterest` (bottom-left origin).
            // Union with the exact character-range box when available so wide retro pixel fonts never get
            // clipped on their trailing glyphs (e.g. "To Move", "Fight", "Story mode", "NORTHWALL").
            var visionBox = observation.boundingBox
            if let charRect = try? candidate.boundingBox(for: candidate.string.startIndex..<candidate.string.endIndex)?.boundingBox,
               charRect.width > 0.001, charRect.height > 0.001
            {
                visionBox = visionBox.union(charRect)
            }
            let screenTopLeftBox = RBTranslationTextGrouper.visionToTopLeft(visionBox)
            lines.append(
                RBRecognizedLine(
                    text: text,
                    confidence: candidate.confidence,
                    screenNormalizedBox: screenTopLeftBox,
                    screenIndex: screen.screenIndex,
                    screenOutputRect: screen.outputRect,
                    screenSourceRect: screen.sourceRect
                )
            )
        }
        return lines
    }

    private func configureRecognitionLanguages(
        on request: VNRecognizeTextRequest,
        preferredSourceLanguage: String,
        targetLanguage: String,
        installedSourceLanguages: Set<String>
    ) {
        let normalized = RBTranslationSettings.normalizeLanguageCode(preferredSourceLanguage, allowAuto: true)
        guard let supported = try? request.supportedRecognitionLanguages(), !supported.isEmpty else {
            request.automaticallyDetectsLanguage = true
            return
        }

        func resolveVisionLocales(for code: String) -> [String] {
            let lower = code.lowercased()
            let primary = lower.split(separator: "-").first.map(String.init) ?? lower
            let exact = supported.filter { $0.lowercased() == lower }
            if !exact.isEmpty { return exact }
            return supported.filter {
                $0.lowercased().hasPrefix(primary + "-") || $0.lowercased() == primary
            }
        }

        if normalized == "auto" {
            // Focus Vision on installed source languages first (preventing false Chinese/Indonesian/German
            // hallucinations on 8x8 retro Latin pixel fonts when only English/Japanese models are installed).
            var prioritizedCodes: [String] = []
            if !installedSourceLanguages.isEmpty {
                for code in Self.defaultAutoPriorityCodes where installedSourceLanguages.contains(code) {
                    prioritizedCodes.append(code)
                }
                for code in installedSourceLanguages.sorted() where !prioritizedCodes.contains(code) {
                    prioritizedCodes.append(code)
                }
            } else {
                prioritizedCodes = Self.defaultAutoPriorityCodes
            }

            var visionLocales: [String] = []
            for code in prioritizedCodes {
                for loc in resolveVisionLocales(for: code) where !visionLocales.contains(loc) {
                    visionLocales.append(loc)
                }
            }

            if !visionLocales.isEmpty {
                request.recognitionLanguages = visionLocales
                // When only Latin models are installed in auto mode, disabling Vision's unbounded
                // cross-script auto-detector eliminates Chinese glyph hallucinations on pixel digits.
                let hasInstalledNonLatin = !installedSourceLanguages.isDisjoint(with: Self.nonLatinGameCodes)
                let disableWildcardAuto = !installedSourceLanguages.isEmpty && !hasInstalledNonLatin
                request.automaticallyDetectsLanguage = !disableWildcardAuto
            } else {
                request.automaticallyDetectsLanguage = true
            }
            return
        }

        var matched = resolveVisionLocales(for: normalized)
        if !matched.isEmpty {
            let primary = normalized.lowercased().split(separator: "-").first.map(String.init) ?? normalized.lowercased()
            // Keep English as secondary fallback for HUD words/numerals inside Japanese/Chinese/Korean games.
            if primary != "en", let en = supported.first(where: { $0.lowercased().hasPrefix("en") }) {
                matched.append(en)
            }
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = matched
        } else {
            request.automaticallyDetectsLanguage = true
        }
    }

    /// Identifies the dominant language of recognized lines using script cues + Apple `NLLanguageRecognizer`.
    /// Backward-compatible overload preserving existing call sites and tests.
    public static func detectDominantLanguage(
        from lines: [RBRecognizedLine],
        preferredSourceLanguage: String
    ) -> String? {
        detectDominantLanguage(
            from: lines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: nil,
            installedSourceLanguages: []
        )
    }

    /// Identifies the dominant language from meaningful game text while strongly favoring installed
    /// offline source languages over noisy false-positive hypotheses (e.g. Indonesian on retro OCR noise).
    public static func detectDominantLanguage(
        from lines: [RBRecognizedLine],
        preferredSourceLanguage: String,
        targetLanguage: String?,
        installedSourceLanguages: Set<String>
    ) -> String? {
        let normalizedPref = RBTranslationSettings.normalizeLanguageCode(preferredSourceLanguage, allowAuto: true)
        if normalizedPref != "auto" {
            return normalizedPref
        }

        // Filter out HUD counters/noisy fragments before language identification so score digits
        // never poison dialogue language detection.
        let meaningfulLines = lines.filter { RBTranslationTextGrouper.isMeaningfulGameText($0.text) }
        let sourceLines = meaningfulLines.isEmpty ? lines : meaningfulLines
        let combined = sourceLines.map(\.text).joined(separator: " ")
        guard !combined.isEmpty else { return nil }

        // 1. Deterministic non-Latin script detection.
        var kanaCount = 0
        var hangulCount = 0
        var hanCount = 0
        var cyrillicCount = 0
        var arabicCount = 0
        var latinCount = 0
        for scalar in combined.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF:
                kanaCount += 1
            case 0xAC00...0xD7AF, 0x1100...0x11FF:
                hangulCount += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                hanCount += 1
            case 0x0400...0x04FF:
                cyrillicCount += 1
            case 0x0600...0x06FF:
                arabicCount += 1
            case 0x0041...0x005A, 0x0061...0x007A, 0x00C0...0x024F:
                latinCount += 1
            default:
                break
            }
        }
        if kanaCount >= 2 { return "ja" }
        if hangulCount >= 2 { return "ko" }
        if hanCount >= 2 && kanaCount == 0 && latinCount < hanCount * 3 { return "zh-Hans" }
        if cyrillicCount >= 3 && cyrillicCount > latinCount { return "ru" }
        if arabicCount >= 2 && arabicCount > latinCount { return "ar" }

        let targetNorm = targetLanguage.map { RBTranslationSettings.normalizeLanguageCode($0, allowAuto: false) }

        // 2. Statistical identification via Apple NaturalLanguage, preferring installed offline models.
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)

        let hypotheses = recognizer.languageHypotheses(withMaximum: 5)
            .sorted { $0.value > $1.value }
            .compactMap { (lang, prob) -> (code: String, prob: Double)? in
                guard lang != .undetermined else { return nil }
                let code: String
                switch lang {
                case .simplifiedChinese: code = "zh-Hans"
                case .traditionalChinese: code = "zh-Hant"
                default:
                    code = RBTranslationSettings.normalizeLanguageCode(lang.rawValue, allowAuto: false)
                }
                return (code, prob)
            }

        if !installedSourceLanguages.isEmpty {
            // If the text is clearly already in the target language with very high confidence
            // and no installed foreign language competes, keep target language.
            if let top = hypotheses.first, top.code == targetNorm, top.prob >= 0.88 {
                return top.code
            }
            // Prefer the highest-probability installed source language matching this script.
            if let installedMatch = hypotheses.first(where: {
                installedSourceLanguages.contains($0.code)
                    && $0.code != targetNorm
                    && $0.prob >= 0.08
                    && (latinCount == 0 || !Self.nonLatinGameCodes.contains($0.code))
            }) {
                return installedMatch.code
            }
            // Short Latin game labels ("START", "PRESS B", "NEW GAME") where NLLanguageRecognizer
            // hesitates or guesses a non-installed language (e.g. Indonesian on pixel fonts):
            // fall back cleanly to an installed Latin source language (preferring English).
            if latinCount >= 2 {
                if installedSourceLanguages.contains("en") && targetNorm != "en" {
                    return "en"
                }
                if let anyInstalledLatin = Self.defaultAutoPriorityCodes.first(where: {
                    installedSourceLanguages.contains($0) && !Self.nonLatinGameCodes.contains($0) && $0 != targetNorm
                }) {
                    return anyInstalledLatin
                }
            }
        }

        if let top = hypotheses.first {
            return top.code
        }
        if hanCount >= 2 { return "zh-Hans" }
        if latinCount >= 2 && targetNorm != "en" { return "en" }
        return nil
    }

    public static func cgImageOrientation(
        forRotationSteps steps: Int,
        verticallyFlipped: Bool = false
    ) -> CGImagePropertyOrientation {
        let rot = ((steps % 4) + 4) % 4
        if verticallyFlipped {
            switch rot {
            case 1: return .leftMirrored
            case 2: return .upMirrored
            case 3: return .rightMirrored
            default: return .downMirrored
            }
        }
        switch rot {
        case 1: return .left
        case 2: return .down
        case 3: return .right
        default: return .up
        }
    }
}
