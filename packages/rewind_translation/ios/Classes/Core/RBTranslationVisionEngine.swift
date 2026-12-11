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

    public init() {}

    /// Dynamically queries the recognition languages supported by Apple Vision on this iOS device/version.
    public static func supportedRecognitionLanguages(accurate: Bool = true) -> [String] {
        let request = VNRecognizeTextRequest()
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
        verticallyFlipped: Bool = false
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
                useFastRecognition: useFastRecognition
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage
        )
        return OCRResult(lines: allLines, detectedLanguage: detected, elapsedMs: elapsedMs)
    }

    /// Recognizes text inside a `CGImage` across one or more normalized screen regions.
    public func recognize(
        cgImage: CGImage,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false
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
                useFastRecognition: useFastRecognition
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage
        )
        return OCRResult(lines: allLines, detectedLanguage: detected, elapsedMs: elapsedMs)
    }

    private func performRecognition(
        handler: VNImageRequestHandler,
        screen: RBTranslationScreenRegion,
        preferredSourceLanguage: String,
        useFastRecognition: Bool
    ) -> [RBRecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = useFastRecognition ? .fast : .accurate
        request.usesLanguageCorrection = !useFastRecognition
        request.minimumTextHeight = 0.014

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
            preferredSourceLanguage: preferredSourceLanguage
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
            let screenTopLeftBox = RBTranslationTextGrouper.visionToTopLeft(observation.boundingBox)
            lines.append(
                RBRecognizedLine(
                    text: text,
                    confidence: candidate.confidence,
                    screenNormalizedBox: screenTopLeftBox,
                    screenIndex: screen.screenIndex,
                    screenOutputRect: screen.outputRect
                )
            )
        }
        return lines
    }

    private func configureRecognitionLanguages(
        on request: VNRecognizeTextRequest,
        preferredSourceLanguage: String
    ) {
        let normalized = RBTranslationSettings.normalizeLanguageCode(preferredSourceLanguage, allowAuto: true)
        if normalized == "auto" {
            request.automaticallyDetectsLanguage = true
            return
        }

        guard let supported = try? request.supportedRecognitionLanguages(), !supported.isEmpty else {
            request.automaticallyDetectsLanguage = true
            return
        }

        let targetLower = normalized.lowercased()
        let primary = targetLower.split(separator: "-").first.map(String.init) ?? targetLower

        var matched = supported.filter { $0.lowercased() == targetLower }
        if matched.isEmpty {
            matched = supported.filter {
                $0.lowercased().hasPrefix(primary + "-") || $0.lowercased() == primary
            }
        }

        if !matched.isEmpty {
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
    public static func detectDominantLanguage(
        from lines: [RBRecognizedLine],
        preferredSourceLanguage: String
    ) -> String? {
        let normalizedPref = RBTranslationSettings.normalizeLanguageCode(preferredSourceLanguage, allowAuto: true)
        if normalizedPref != "auto" {
            return normalizedPref
        }

        let combined = lines.map(\.text).joined(separator: " ")
        guard !combined.isEmpty else { return nil }

        // Fast deterministic script cues for short Japanese/Korean RPG lines where statistical NLP can hesitate.
        var kanaCount = 0
        var hangulCount = 0
        var hanCount = 0
        for scalar in combined.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x309F, 0x30A0...0x30FF:
                kanaCount += 1
            case 0xAC00...0xD7AF, 0x1100...0x11FF:
                hangulCount += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                hanCount += 1
            default:
                break
            }
        }
        if kanaCount >= 2 { return "ja" }
        if hangulCount >= 2 { return "ko" }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(combined)
        if let dominant = recognizer.dominantLanguage, dominant != .undetermined {
            switch dominant {
            case .simplifiedChinese: return "zh-Hans"
            case .traditionalChinese: return "zh-Hant"
            default:
                return RBTranslationSettings.normalizeLanguageCode(dominant.rawValue, allowAuto: false)
            }
        }

        if hanCount >= 2 { return "zh-Hans" }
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
