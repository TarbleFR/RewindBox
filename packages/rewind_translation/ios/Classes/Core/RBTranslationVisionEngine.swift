import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import NaturalLanguage
import UIKit
import Vision

/// On-device OCR engine built exclusively on Apple Vision (`VNRecognizeTextRequest`,
/// `VNImageRequestHandler`, `VNRecognizedText`, `VNRecognizedTextObservation`),
/// Apple NaturalLanguage (`NLLanguageRecognizer`), and Apple UIKit (`UITextChecker`).
public struct RBTranslationVisionEngine: Sendable {
    /// Local foreground visual prominence sampled on the clean captured frame (max RGB channel peak
    /// vs local background floor). Using `max(R, G, B)` keeps saturated bright red/blue/yellow game UI
    /// high-prominence (`>= 180`) while separating dim grey/olive background logo watermarks (`< 102`).
    public struct PixelProminence: Sendable, Equatable {
        public let p95MaxChannel: Int
        public let contrastSpan: Int

        public init(p95MaxChannel: Int, contrastSpan: Int) {
            self.p95MaxChannel = p95MaxChannel
            self.contrastSpan = contrastSpan
        }

        public var normalized: Float {
            let peakScore = min(max(Double(p95MaxChannel) / 200.0, 0.0), 1.0)
            let spanScore = min(max(Double(contrastSpan) / 140.0, 0.0), 1.0)
            return Float(min(peakScore, spanScore))
        }

        public var isDimBackgroundWatermark: Bool {
            p95MaxChannel < 100 || (p95MaxChannel < 130 && contrastSpan < 44)
        }

        public static let full = PixelProminence(p95MaxChannel: 255, contrastSpan: 255)
    }

    /// Lightweight read-only RGB sampler over the clean captured frame (`< 0.2 ms` per pass).
    /// Uses nearest-neighbor sampling at up to `320×240` (zero grey-smearing on thin retro glyph strokes)
    /// and scans every pixel inside the tight word rect so crisp white/red/blue text keeps full peak
    /// brightness (`200..255`) while dim background watermarks (`<= 91`) are rejected reliably.
    private struct FrameRGBGrid {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixels: [UInt8]

        init?(cgImage: CGImage, verticallyFlipped: Bool) {
            let w = min(320, max(16, cgImage.width))
            let h = min(240, max(16, cgImage.height))
            let bpr = w * 4
            var buf = [UInt8](repeating: 0, count: bpr * h)
            let cs = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ptr = raw.baseAddress,
                      let ctx = CGContext(
                          data: ptr,
                          width: w,
                          height: h,
                          bitsPerComponent: 8,
                          bytesPerRow: bpr,
                          space: cs,
                          bitmapInfo: bitmapInfo
                      )
                else {
                    return false
                }
                ctx.interpolationQuality = .none
                if verticallyFlipped {
                    ctx.translateBy(x: 0, y: CGFloat(h))
                    ctx.scaleBy(x: 1, y: -1)
                }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            self.width = w
            self.height = h
            self.bytesPerRow = bpr
            self.pixels = buf
        }

        init?(pixelBuffer: CVPixelBuffer, verticallyFlipped: Bool) {
            guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
                return nil
            }
            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            let srcBPR = CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard srcW >= 16, srcH >= 16, srcBPR >= srcW * 4 else { return nil }

            let dstW = min(320, srcW)
            let dstH = min(240, srcH)
            let dstBPR = dstW * 4
            var buf = [UInt8](repeating: 0, count: dstBPR * dstH)
            let srcPtr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<dstH {
                let syRaw = (y * srcH) / dstH
                let sy = verticallyFlipped ? (srcH - 1 - syRaw) : syRaw
                let srcRow = sy * srcBPR
                let dstRow = y * dstBPR
                for x in 0..<dstW {
                    let sx = (x * srcW) / dstW
                    let sOff = srcRow + sx * 4
                    let dOff = dstRow + x * 4
                    buf[dOff] = srcPtr[sOff]
                    buf[dOff + 1] = srcPtr[sOff + 1]
                    buf[dOff + 2] = srcPtr[sOff + 2]
                    buf[dOff + 3] = 255
                }
            }
            self.width = dstW
            self.height = dstH
            self.bytesPerRow = dstBPR
            self.pixels = buf
        }

        func sampleProminence(
            screenBox: CGRect,
            screen: RBTranslationScreenRegion,
            visualProfile: RBTranslationVisualProfile = .textured3D
        ) -> PixelProminence {
            guard screen.rotationSteps == 0 else { return .full }
            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
            let bufRect = CGRect(
                x: screen.sourceRect.origin.x + screenBox.origin.x * screen.sourceRect.width,
                y: screen.sourceRect.origin.y + screenBox.origin.y * screen.sourceRect.height,
                width: screenBox.width * screen.sourceRect.width,
                height: screenBox.height * screen.sourceRect.height
            ).intersection(unit)
            guard !bufRect.isNull, bufRect.width > 0.002, bufRect.height > 0.002 else { return .full }

            // Scan tight glyph bounds for true foreground stroke peak.
            // On `.textured3D`, use the 92nd percentile so 2-5% border pixel bleed from adjacent bright
            // icons/buttons cannot inflate dim background watermarks (`Naz`, `,Oros`, `Super-`), while
            // keeping 98th percentile on `.retroPixel2D` for crisp 1px bitmap strokes.
            let tx0 = max(0, min(width - 1, Int(floor(bufRect.minX * CGFloat(width)))))
            let tx1 = max(tx0, min(width - 1, Int(ceil(bufRect.maxX * CGFloat(width))) - 1))
            let ty0 = max(0, min(height - 1, Int(floor(bufRect.minY * CGFloat(height)))))
            let ty1 = max(ty0, min(height - 1, Int(ceil(bufRect.maxY * CGFloat(height))) - 1))
            let strideX = max(1, (tx1 - tx0 + 1) / 32)
            let strideY = max(1, (ty1 - ty0 + 1) / 16)

            var tightValues: [Int] = []
            tightValues.reserveCapacity(((tx1 - tx0) / strideX + 1) * ((ty1 - ty0) / strideY + 1))
            var py = ty0
            while py <= ty1 {
                let rowOff = py * bytesPerRow
                var px = tx0
                while px <= tx1 {
                    let off = rowOff + px * 4
                    let c0 = Int(pixels[off])
                    let c1 = Int(pixels[off + 1])
                    let c2 = Int(pixels[off + 2])
                    tightValues.append(max(c0, max(c1, c2)))
                    px += strideX
                }
                py += strideY
            }
            guard !tightValues.isEmpty else { return .full }
            tightValues.sort()
            let p02Idx = min(tightValues.count - 1, max(0, (tightValues.count * 2) / 100))
            let peakPercentile = (visualProfile == .textured3D) ? 92 : 98
            let peakIdx = min(tightValues.count - 1, max(0, (tightValues.count * peakPercentile) / 100))
            let p02 = tightValues[p02Idx]
            let peak = tightValues[peakIdx]
            let tightSpan = max(0, peak - p02)

            // Sample padded neighborhood to measure bi-directional local contrast (handles both
            // bright text on dark boxes AND black/dark text on medium-toned colored button pills).
            let padded = bufRect
                .insetBy(dx: -max(0.005, bufRect.width * 0.14), dy: -max(0.005, bufRect.height * 0.18))
                .intersection(unit)
            let px0 = max(0, min(width - 1, Int(floor(padded.minX * CGFloat(width)))))
            let px1 = max(px0, min(width - 1, Int(ceil(padded.maxX * CGFloat(width))) - 1))
            let py0 = max(0, min(height - 1, Int(floor(padded.minY * CGFloat(height)))))
            let py1 = max(py0, min(height - 1, Int(ceil(padded.maxY * CGFloat(height))) - 1))
            let pStrideX = max(1, (px1 - px0 + 1) / 12)
            let pStrideY = max(1, (py1 - py0 + 1) / 8)

            var bgValues: [Int] = []
            bgValues.reserveCapacity(((px1 - px0) / pStrideX + 1) * ((py1 - py0) / pStrideY + 1))
            var by = py0
            while by <= py1 {
                let rowOff = by * bytesPerRow
                var bx = px0
                while bx <= px1 {
                    let off = rowOff + bx * 4
                    let c0 = Int(pixels[off])
                    let c1 = Int(pixels[off + 1])
                    let c2 = Int(pixels[off + 2])
                    bgValues.append(max(c0, max(c1, c2)))
                    bx += pStrideX
                }
                by += pStrideY
            }
            guard !bgValues.isEmpty else { return PixelProminence(p95MaxChannel: peak, contrastSpan: tightSpan) }
            bgValues.sort()
            let p15 = bgValues[min(bgValues.count - 1, max(0, (bgValues.count * 15) / 100))]
            let p85 = bgValues[min(bgValues.count - 1, max(0, (bgValues.count * 85) / 100))]
            let effectiveSpan = max(tightSpan, max(peak - p15, p85 - p02))
            return PixelProminence(p95MaxChannel: peak, contrastSpan: max(0, effectiveSpan))
        }
    }

    public struct WordBoxSample: Sendable, Equatable {
        public let text: String
        public let screenNormalizedBox: CGRect
        public let prominence: PixelProminence

        public init(text: String, screenNormalizedBox: CGRect, prominence: PixelProminence = .full) {
            self.text = text
            self.screenNormalizedBox = screenNormalizedBox
            self.prominence = prominence
        }
    }

    /// Detailed `@MainActor` orthographic diagnostics returned by `evaluateSpellDiagnosticsOnMain`.
    public struct SpellDiagnostics: Sendable, Equatable {
        public let score: Double
        public let checkedWords: Int
        public let misspelledWords: Int
        public let hasSevereCorruption: Bool
        public let severeMisspelledTokens: [String]
        public let allMisspelledTokens: [String]

        public init(
            score: Double,
            checkedWords: Int,
            misspelledWords: Int,
            hasSevereCorruption: Bool,
            severeMisspelledTokens: [String],
            allMisspelledTokens: [String] = []
        ) {
            self.score = score
            self.checkedWords = checkedWords
            self.misspelledWords = misspelledWords
            self.hasSevereCorruption = hasSevereCorruption
            self.severeMisspelledTokens = severeMisspelledTokens
            self.allMisspelledTokens = allMisspelledTokens.isEmpty ? severeMisspelledTokens : allMisspelledTokens
        }

        public static let clean = SpellDiagnostics(
            score: 1.0,
            checkedWords: 0,
            misspelledWords: 0,
            hasSevereCorruption: false,
            severeMisspelledTokens: [],
            allMisspelledTokens: []
        )
    }

    public struct OCRResult: Sendable {
        public let lines: [RBRecognizedLine]
        public let detectedLanguage: String?
        public let elapsedMs: Double
        /// True when OCR scanned a localized sub-region instead of the full screen.
        public let isLocalizedROI: Bool

        public init(
            lines: [RBRecognizedLine],
            detectedLanguage: String?,
            elapsedMs: Double,
            isLocalizedROI: Bool = false
        ) {
            self.lines = lines
            self.detectedLanguage = detectedLanguage
            self.elapsedMs = elapsedMs
            self.isLocalizedROI = isLocalizedROI
        }
    }

    private static let nonLatinGameCodes: Set<String> = ["ja", "zh-Hans", "zh-Hant", "ko", "ru", "ar", "uk", "th", "hi", "he"]
    private static let defaultAutoPriorityCodes: [String] = [
        "en", "ja", "zh-Hans", "zh-Hant", "ko", "fr", "de", "es", "it", "pt", "ru",
    ]
    private static let controllerButtonLetters: Set<String> = ["A", "B", "X", "Y", "L", "R", "Z"]
    private static let buttonConfusionGlyphs: Set<String> = ["1", "0", "8", "7", "!", "|", "/", "?", "i", "l", "I", "¡"]
    private static let buttonSlotVerbs: Set<String> = ["press", "hold", "push", "tap", "hit"]
    private static let standaloneHonorificWords: Set<String> = [
        "sir", "lord", "lady", "master", "mistress", "king", "queen", "prince", "princess",
        "captain", "general", "commander", "chief", "elder",
        "mr", "mrs", "ms", "miss", "dr", "prof",
    ]
    private static let knownProseAcronymsAndButtons: Set<String> = [
        "hp", "mp", "sp", "lv", "xp", "exp", "vs", "ok", "start", "select", "home",
        "plus", "minus", "ctrl", "shift", "esc", "alt", "tab", "snes", "nes", "n64",
        "gba", "gbc", "nds", "3ds", "psp", "ps1", "ps2", "ps3", "rpg", "fps", "cpu",
        "gpu", "ram", "rom", "bgm", "sfx", "hud", "ui", "ai", "ko", "tv", "pc",
        "usa", "eur", "jpn", "pal", "ntsc", "all", "not", "now", "yes", "end", "new",
        "out", "off", "one", "two", "you", "the", "and", "for", "but", "war", "god",
        "man", "day", "way", "top", "low", "max", "min", "enix", "hal", "sega", "sony",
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
    /// When `localizedSourceROI` is provided, restricts Vision OCR to the intersecting dirty sub-region
    /// (cutting latency on localized dialogue/menu updates) and remaps boxes back to full screen coordinates.
    public struct EnhancedROICrop: @unchecked Sendable {
        public let image: CGImage
        public let contentNormalizedRect: CGRect
        public let wasInvertedToDarkOnLight: Bool
        public let borderFillLuma: UInt8

        public init(
            image: CGImage,
            contentNormalizedRect: CGRect,
            wasInvertedToDarkOnLight: Bool,
            borderFillLuma: UInt8
        ) {
            self.image = image
            self.contentNormalizedRect = contentNormalizedRect
            self.wasInvertedToDarkOnLight = wasInvertedToDarkOnLight
            self.borderFillLuma = borderFillLuma
        }
    }

    public func recognize(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false,
        targetLanguage: String = "fr",
        installedSourceLanguages: Set<String> = [],
        sessionDominantLanguage: String? = nil,
        localizedSourceROI: CGRect? = nil,
        visualProfile: RBTranslationVisualProfile = .textured3D,
        forceNonLatinProbe: Bool = false
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
        let rgbGrid = FrameRGBGrid(pixelBuffer: pixelBuffer, verticallyFlipped: verticallyFlipped)
        var allLines: [RBRecognizedLine] = []
        var usedLocalized = false

        for screen in activeScreens {
            let subROI = Self.screenLocalROI(for: screen, bufferROI: localizedSourceROI)
            if localizedSourceROI != nil && subROI == nil {
                continue
            }
            if subROI != nil {
                usedLocalized = true
            }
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
                screenSubROI: subROI,
                preferredSourceLanguage: preferredSourceLanguage,
                useFastRecognition: useFastRecognition,
                targetLanguage: targetLanguage,
                installedSourceLanguages: installedSourceLanguages,
                sessionDominantLanguage: sessionDominantLanguage,
                rgbGrid: rgbGrid,
                visualProfile: visualProfile,
                forceNonLatinProbe: forceNonLatinProbe
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages,
            sessionDominantLanguage: sessionDominantLanguage
        )
        return OCRResult(
            lines: allLines,
            detectedLanguage: detected,
            elapsedMs: elapsedMs,
            isLocalizedROI: usedLocalized
        )
    }

    /// Recognizes text inside a `CGImage` across one or more normalized screen regions.
    public func recognize(
        cgImage: CGImage,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false,
        targetLanguage: String = "fr",
        installedSourceLanguages: Set<String> = [],
        sessionDominantLanguage: String? = nil,
        localizedSourceROI: CGRect? = nil,
        visualProfile: RBTranslationVisualProfile = .textured3D,
        forceNonLatinProbe: Bool = false
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
        let rgbGrid = FrameRGBGrid(cgImage: cgImage, verticallyFlipped: verticallyFlipped)
        var allLines: [RBRecognizedLine] = []
        var usedLocalized = false

        for screen in activeScreens {
            let subROI = Self.screenLocalROI(for: screen, bufferROI: localizedSourceROI)
            if localizedSourceROI != nil && subROI == nil {
                continue
            }
            if subROI != nil {
                usedLocalized = true
            }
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
                screenSubROI: subROI,
                preferredSourceLanguage: preferredSourceLanguage,
                useFastRecognition: useFastRecognition,
                targetLanguage: targetLanguage,
                installedSourceLanguages: installedSourceLanguages,
                sessionDominantLanguage: sessionDominantLanguage,
                rgbGrid: rgbGrid,
                visualProfile: visualProfile,
                forceNonLatinProbe: forceNonLatinProbe
            )
            allLines.append(contentsOf: lines)
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: allLines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages,
            sessionDominantLanguage: sessionDominantLanguage
        )
        return OCRResult(
            lines: allLines,
            detectedLanguage: detected,
            elapsedMs: elapsedMs,
            isLocalizedROI: usedLocalized
        )
    }

    /// Performs a targeted, high-precision second-pass OCR strictly on one uncertain or unrecognized
    /// region (`screenROI` in screen-local `[0, 1] x [0, 1]` top-left coordinates):
    /// 1. Crops ONLY the uncertain ROI from the already-captured frame (zero GPU stall).
    /// 2. Applies local luminance contrast stretching, polarity normalization (converting bright text
    ///    on dark dialogue boxes into crisp dark-on-light canvas optimal for Apple Vision), uniform
    ///    solid border padding to eliminate edge glyph clipping, and gentle vertical aspect expansion.
    /// 3. Runs `.accurate` Vision OCR on the enhanced crop and remaps boxes through the padded inset
    ///    cleanly back to screen coordinates.
    public func recognizeEnhancedROI(
        frame: RBTranslationCapturedFrame,
        screen: RBTranslationScreenRegion,
        screenROI: CGRect,
        preferredSourceLanguage: String,
        targetLanguage: String,
        installedSourceLanguages: Set<String>,
        sessionDominantLanguage: String?
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clampedROI = screenROI.intersection(unit)
        guard !clampedROI.isNull, clampedROI.width >= 0.03, clampedROI.height >= 0.02 else {
            return OCRResult(lines: [], detectedLanguage: sessionDominantLanguage, elapsedMs: 0, isLocalizedROI: true)
        }

        let bufferROI = CGRect(
            x: screen.sourceRect.origin.x + clampedROI.origin.x * screen.sourceRect.width,
            y: screen.sourceRect.origin.y + clampedROI.origin.y * screen.sourceRect.height,
            width: clampedROI.width * screen.sourceRect.width,
            height: clampedROI.height * screen.sourceRect.height
        ).intersection(unit)
        guard !bufferROI.isNull, bufferROI.width >= 0.02, bufferROI.height >= 0.02 else {
            return OCRResult(lines: [], detectedLanguage: sessionDominantLanguage, elapsedMs: 0, isLocalizedROI: true)
        }

        let payloadAspect: CGFloat = {
            switch frame.payload {
            case let .cgImage(img):
                return img.height > 0 ? CGFloat(img.width) / CGFloat(img.height) : 1.0
            case let .pixelBuffer(pb):
                let h = CVPixelBufferGetHeight(pb)
                return h > 0 ? CGFloat(CVPixelBufferGetWidth(pb)) / CGFloat(h) : 1.0
            }
        }()
        let aspectBoost: CGFloat
        if payloadAspect > 1.85 {
            aspectBoost = 1.48
        } else {
            aspectBoost = frame.visualProfile == .retroPixel2D ? 1.32 : 1.24
        }
        guard let enhanced = Self.makeContrastEnhancedROICropWithInsets(
            from: frame.payload,
            normalizedBufferROI: bufferROI,
            verticallyFlipped: frame.verticallyFlipped,
            verticalAspectBoost: aspectBoost
        ) else {
            return OCRResult(lines: [], detectedLanguage: sessionDominantLanguage, elapsedMs: 0, isLocalizedROI: true)
        }

        let orientation = Self.cgImageOrientation(
            forRotationSteps: screen.rotationSteps,
            verticallyFlipped: false
        )
        let handler = VNImageRequestHandler(cgImage: enhanced.image, orientation: orientation, options: [:])
        let cropScreen = RBTranslationScreenRegion(
            screenIndex: screen.screenIndex,
            sourceRect: unit,
            outputRect: screen.outputRect,
            rotationSteps: screen.rotationSteps
        )
        let rawLines = performRecognition(
            handler: handler,
            screen: cropScreen,
            screenSubROI: nil,
            preferredSourceLanguage: preferredSourceLanguage,
            useFastRecognition: false,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages,
            sessionDominantLanguage: sessionDominantLanguage,
            minimumTextHeightOverride: 0.03,
            visualProfile: frame.visualProfile
        )

        let cr = enhanced.contentNormalizedRect
        let cw = max(0.01, cr.width)
        let ch = max(0.01, cr.height)
        let remappedLines = rawLines.map { line -> RBRecognizedLine in
            let b = line.screenNormalizedBox
            let ux = min(max((b.origin.x - cr.origin.x) / cw, 0.0), 1.0)
            let uy = min(max((b.origin.y - cr.origin.y) / ch, 0.0), 1.0)
            let uw = min(max(b.width / cw, 0.005), 1.0 - ux)
            let uh = min(max(b.height / ch, 0.008), 1.0 - uy)
            let mapped = CGRect(
                x: clampedROI.origin.x + ux * clampedROI.width,
                y: clampedROI.origin.y + uy * clampedROI.height,
                width: uw * clampedROI.width,
                height: uh * clampedROI.height
            ).intersection(unit)
            return RBRecognizedLine(
                text: line.text,
                confidence: line.confidence,
                screenNormalizedBox: mapped.isNull ? clampedROI : mapped,
                screenIndex: screen.screenIndex,
                screenOutputRect: screen.outputRect,
                screenSourceRect: screen.sourceRect,
                foregroundProminence: line.foregroundProminence,
                alternativeTexts: line.alternativeTexts
            )
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let detected = Self.detectDominantLanguage(
            from: remappedLines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages,
            sessionDominantLanguage: sessionDominantLanguage
        )
        return OCRResult(
            lines: remappedLines,
            detectedLanguage: detected,
            elapsedMs: elapsedMs,
            isLocalizedROI: true
        )
    }

    /// Crops a normalized ROI from a BGRA8 `CVPixelBuffer` or `CGImage`, stretches local contrast
    /// using robust p12/p96 luma bounds, normalizes bright-on-dark into crisp dark-on-light canvas,
    /// adds uniform background-matched border padding to prevent edge glyph clipping, and returns
    /// both the padded grayscale `CGImage` and its normalized content inset rect.
    public static func makeContrastEnhancedROICropWithInsets(
        from payload: RBTranslationCapturedFrame.Payload,
        normalizedBufferROI: CGRect,
        verticallyFlipped: Bool = false,
        verticalAspectBoost: CGFloat = 1.24
    ) -> EnhancedROICrop? {
        let sourceCG: CGImage?
        switch payload {
        case let .cgImage(img):
            sourceCG = img
        case let .pixelBuffer(pb):
            sourceCG = makeCGImageCrop(from: pb, normalizedROI: normalizedBufferROI, verticallyFlipped: verticallyFlipped)
        }
        guard let baseImg = sourceCG else { return nil }

        let cropped: CGImage
        switch payload {
        case .pixelBuffer:
            cropped = baseImg
        case .cgImage:
            let w = CGFloat(baseImg.width)
            let h = CGFloat(baseImg.height)
            let px = max(0, Int(floor(normalizedBufferROI.minX * w)))
            let pyRaw = verticallyFlipped
                ? max(0, Int(floor((1.0 - normalizedBufferROI.maxY) * h)))
                : max(0, Int(floor(normalizedBufferROI.minY * h)))
            let pw = max(8, min(baseImg.width - px, Int(ceil(normalizedBufferROI.width * w))))
            let ph = max(8, min(baseImg.height - pyRaw, Int(ceil(normalizedBufferROI.height * h))))
            guard let sub = baseImg.cropping(to: CGRect(x: px, y: pyRaw, width: pw, height: ph)) else {
                return nil
            }
            cropped = sub
        }

        let srcW = cropped.width
        let srcH = cropped.height
        guard srcW >= 8, srcH >= 8 else { return nil }

        // Compute smooth target dimensions: keep text tall enough for Vision while boosting
        // wide flat retro glyphs gently vertically (`1.24×..1.32×`), capped to stay fast (< 50 ms OCR).
        let minTargetH: CGFloat = 180.0
        let maxTargetDim: CGFloat = 768.0
        let rawScale = max(1.0, minTargetH / CGFloat(srcH))
        var dstW = CGFloat(srcW) * rawScale
        var dstH = CGFloat(srcH) * rawScale * max(1.0, min(verticalAspectBoost, 1.55))
        let maxDim = max(dstW, dstH)
        if maxDim > maxTargetDim {
            let down = maxTargetDim / maxDim
            dstW *= down
            dstH *= down
        }
        let outW = max(16, Int(dstW.rounded()) & ~1)
        let outH = max(16, Int(dstH.rounded()) & ~1)

        // Render cropped region into a clean 8-bit grayscale buffer with smooth high-quality scaling,
        // then apply robust local contrast stretching (suppressing faint shadows & boosting glyph crispness).
        var gray = [UInt8](repeating: 0, count: outW * outH)
        let grayCS = CGColorSpaceCreateDeviceGray()
        let ok = gray.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: outW,
                      height: outH,
                      bitsPerComponent: 8,
                      bytesPerRow: outW,
                      space: grayCS,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }
            ctx.interpolationQuality = .high
            if verticallyFlipped {
                ctx.translateBy(x: 0, y: CGFloat(outH))
                ctx.scaleBy(x: 1, y: -1)
            }
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            return true
        }
        guard ok else { return nil }

        var hist = [Int](repeating: 0, count: 256)
        for px in gray {
            hist[Int(px)] += 1
        }
        let total = gray.count
        let lowTarget = max(1, (total * 12) / 100)
        let medianTarget = max(1, total / 2)
        let highTarget = max(lowTarget + 1, (total * 96) / 100)
        var acc = 0
        var lowVal = 0
        var medianVal = 128
        var highVal = 255
        var foundLow = false
        var foundMedian = false
        for v in 0..<256 {
            acc += hist[v]
            if !foundLow && acc >= lowTarget {
                lowVal = v
                foundLow = true
            }
            if !foundMedian && acc >= medianTarget {
                medianVal = v
                foundMedian = true
            }
            if acc >= highTarget {
                highVal = v
                break
            }
        }
        let span = highVal - lowVal
        if span >= 28 && (lowVal > 12 || highVal < 240) {
            var lut = [UInt8](repeating: 0, count: 256)
            for v in 0..<256 {
                if v <= lowVal {
                    lut[v] = 0
                } else if v >= highVal {
                    lut[v] = 255
                } else {
                    lut[v] = UInt8(clamping: ((v - lowVal) * 255) / span)
                }
            }
            for i in 0..<gray.count {
                gray[i] = lut[Int(gray[i])]
            }
            // Recompute post-stretch median accurately.
            medianVal = max(0, min(255, span > 0 ? ((medianVal - lowVal) * 255) / span : medianVal))
        }

        // Measure perimeter luminance to detect background polarity and match border padding cleanly.
        var borderSum = 0
        var borderCount = 0
        let edgeRows = min(2, outH)
        for y in 0..<edgeRows {
            let topOff = y * outW
            let botOff = (outH - 1 - y) * outW
            for x in 0..<outW {
                borderSum += Int(gray[topOff + x]) + Int(gray[botOff + x])
                borderCount += 2
            }
        }
        let edgeCols = min(2, outW)
        if outH > edgeRows * 2 {
            for y in edgeRows..<(outH - edgeRows) {
                let rowOff = y * outW
                for x in 0..<edgeCols {
                    borderSum += Int(gray[rowOff + x]) + Int(gray[rowOff + (outW - 1 - x)])
                    borderCount += 2
                }
            }
        }
        let borderMean = borderCount > 0 ? (borderSum / borderCount) : medianVal

        // Polarity normalization: invert bright-on-dark retro/dialogue crops to crisp dark-ink on
        // light background (Apple Vision's highest-accuracy domain), leaving light-bg UI unchanged.
        let invertedToDarkOnLight = (borderMean < 96 && medianVal < 110)
        if invertedToDarkOnLight {
            for i in 0..<gray.count {
                gray[i] = 255 &- gray[i]
            }
        }
        let rawFill = invertedToDarkOnLight ? (255 - borderMean) : borderMean
        let borderFill = UInt8(clamping: rawFill >= 232 ? 255 : rawFill)

        // Add generous uniform solid border padding so edge glyphs never clip against image boundaries.
        let padX = max(20, min(40, outW / 12)) & ~1
        let padY = max(16, min(32, outH / 6)) & ~1
        let paddedW = outW + padX * 2
        let paddedH = outH + padY * 2
        var paddedGray = [UInt8](repeating: borderFill, count: paddedW * paddedH)
        gray.withUnsafeBufferPointer { srcBuf in
            paddedGray.withUnsafeMutableBufferPointer { dstBuf in
                guard let sBase = srcBuf.baseAddress, let dBase = dstBuf.baseAddress else { return }
                for y in 0..<outH {
                    let sPtr = sBase + y * outW
                    let dPtr = dBase + (y + padY) * paddedW + padX
                    memcpy(dPtr, sPtr, outW)
                }
            }
        }

        let data = Data(paddedGray)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgOut = CGImage(
                  width: paddedW,
                  height: paddedH,
                  bitsPerComponent: 8,
                  bitsPerPixel: 8,
                  bytesPerRow: paddedW,
                  space: grayCS,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              )
        else {
            return nil
        }

        let contentRect = CGRect(
            x: CGFloat(padX) / CGFloat(paddedW),
            y: CGFloat(padY) / CGFloat(paddedH),
            width: CGFloat(outW) / CGFloat(paddedW),
            height: CGFloat(outH) / CGFloat(paddedH)
        )
        return EnhancedROICrop(
            image: cgOut,
            contentNormalizedRect: contentRect,
            wasInvertedToDarkOnLight: invertedToDarkOnLight,
            borderFillLuma: borderFill
        )
    }

    public static func makeContrastEnhancedROICrop(
        from payload: RBTranslationCapturedFrame.Payload,
        normalizedBufferROI: CGRect,
        verticallyFlipped: Bool = false,
        verticalAspectBoost: CGFloat = 1.24
    ) -> CGImage? {
        makeContrastEnhancedROICropWithInsets(
            from: payload,
            normalizedBufferROI: normalizedBufferROI,
            verticallyFlipped: verticallyFlipped,
            verticalAspectBoost: verticalAspectBoost
        )?.image
    }

    private static func makeCGImageCrop(
        from pixelBuffer: CVPixelBuffer,
        normalizedROI: CGRect,
        verticallyFlipped: Bool
    ) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width >= 8, height >= 8, bpr >= width * 4 else { return nil }

        let x0 = max(0, min(width - 1, Int(floor(normalizedROI.minX * CGFloat(width)))))
        let y0Norm = verticallyFlipped ? (1.0 - normalizedROI.maxY) : normalizedROI.minY
        let y0 = max(0, min(height - 1, Int(floor(y0Norm * CGFloat(height)))))
        let cw = max(8, min(width - x0, Int(ceil(normalizedROI.width * CGFloat(width)))))
        let ch = max(8, min(height - y0, Int(ceil(normalizedROI.height * CGFloat(height)))))

        let dstBPR = cw * 4
        var copy = Data(count: dstBPR * ch)
        let srcPtr = base.assumingMemoryBound(to: UInt8.self)
        copy.withUnsafeMutableBytes { dstRaw in
            guard let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0..<ch {
                let srcOffset = (y0 + row) * bpr + x0 * 4
                let dstOffset = row * dstBPR
                memcpy(dstPtr + dstOffset, srcPtr + srcOffset, dstBPR)
            }
        }
        guard let provider = CGDataProvider(data: copy as CFData) else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue
        return CGImage(
            width: cw,
            height: ch,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dstBPR,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public static func screenLocalROI(
        for screen: RBTranslationScreenRegion,
        bufferROI: CGRect?
    ) -> CGRect? {
        guard let bufferROI else { return nil }
        let inter = screen.sourceRect.intersection(bufferROI)
        guard !inter.isNull, inter.width > 0.01, inter.height > 0.01 else {
            return nil
        }
        let rx = (inter.minX - screen.sourceRect.minX) / max(0.001, screen.sourceRect.width)
        let ry = (inter.minY - screen.sourceRect.minY) / max(0.001, screen.sourceRect.height)
        let rw = inter.width / max(0.001, screen.sourceRect.width)
        let rh = inter.height / max(0.001, screen.sourceRect.height)
        return CGRect(x: rx, y: ry, width: rw, height: rh)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func performRecognition(
        handler: VNImageRequestHandler,
        screen: RBTranslationScreenRegion,
        screenSubROI: CGRect?,
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        targetLanguage: String,
        installedSourceLanguages: Set<String>,
        sessionDominantLanguage: String?,
        minimumTextHeightOverride: Float? = nil,
        rgbGrid: FrameRGBGrid? = nil,
        visualProfile: RBTranslationVisualProfile = .textured3D,
        forceNonLatinProbe: Bool = false
    ) -> [RBRecognizedLine] {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = useFastRecognition ? .fast : .accurate
        request.usesLanguageCorrection = !useFastRecognition
        request.minimumTextHeight = minimumTextHeightOverride ?? 0.010

        // Map top-left screen crop rect (intersected with optional localized dirty ROI)
        // into Apple Vision's bottom-left regionOfInterest.
        let src = screen.sourceRect
        let activeTopLeftInBuffer: CGRect
        if let sub = screenSubROI {
            activeTopLeftInBuffer = CGRect(
                x: src.origin.x + sub.origin.x * src.width,
                y: src.origin.y + sub.origin.y * src.height,
                width: sub.width * src.width,
                height: sub.height * src.height
            )
        } else {
            activeTopLeftInBuffer = src
        }
        let visionROI = CGRect(
            x: activeTopLeftInBuffer.origin.x,
            y: max(0.0, 1.0 - activeTopLeftInBuffer.origin.y - activeTopLeftInBuffer.size.height),
            width: activeTopLeftInBuffer.size.width,
            height: activeTopLeftInBuffer.size.height
        )
        request.regionOfInterest = visionROI

        configureRecognitionLanguages(
            on: request,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: targetLanguage,
            installedSourceLanguages: installedSourceLanguages,
            sessionDominantLanguage: sessionDominantLanguage,
            forceNonLatinProbe: forceNonLatinProbe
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
            let candidates = observation.topCandidates(3)
            guard let chosen = Self.selectBestCandidate(from: candidates) else {
                continue
            }
            let rawString = chosen.string
            let text = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var alternativeTexts: [String] = []
            alternativeTexts.reserveCapacity(candidates.count)
            for candidate in candidates {
                let cText = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cText.isEmpty, cText != text, !alternativeTexts.contains(cText) else { continue }
                alternativeTexts.append(cText)
            }

            func mapVisionBoxToScreen(_ vBox: CGRect) -> CGRect {
                let localTopLeftBox = RBTranslationTextGrouper.visionToTopLeft(vBox)
                if let sub = screenSubROI {
                    return CGRect(
                        x: sub.origin.x + localTopLeftBox.origin.x * sub.width,
                        y: sub.origin.y + localTopLeftBox.origin.y * sub.height,
                        width: localTopLeftBox.width * sub.width,
                        height: localTopLeftBox.height * sub.height
                    )
                }
                return localTopLeftBox
            }

            var visionBox = observation.boundingBox
            if let charRect = try? chosen.boundingBox(for: rawString.startIndex..<rawString.endIndex)?.boundingBox,
               charRect.width > 0.001, charRect.height > 0.001
            {
                visionBox = visionBox.union(charRect)
            }
            let observationScreenBox = mapVisionBoxToScreen(visionBox)

            // Extract per-word bounding boxes when Vision returned multiple whitespace-separated words
            // so fused portrait grid rows ("YOSHI KIRBY FOX"), foreground+watermark collisions
            // ("OPTION Smash P", "Se VS uper Mode"), and trailing score counters ("Total High Score 00000001000")
            // split cleanly at their real pixel boundaries — while preserving Vision's full line-height
            // bounding box whenever the line stays intact (avoiding tight cap-height vertical shrinkage).
            let wordRanges = Self.whitespaceWordRanges(in: rawString)
            if wordRanges.count >= 2 {
                var samples: [WordBoxSample] = []
                samples.reserveCapacity(wordRanges.count)
                var allMapped = true
                for range in wordRanges {
                    let word = String(rawString[range])
                    guard let rect = try? chosen.boundingBox(for: range)?.boundingBox,
                          rect.width > 0.001, rect.height > 0.001
                    else {
                        allMapped = false
                        break
                    }
                    let screenBox = mapVisionBoxToScreen(rect)
                    let prom = rgbGrid?.sampleProminence(
                        screenBox: screenBox,
                        screen: screen,
                        visualProfile: visualProfile
                    ) ?? .full
                    samples.append(WordBoxSample(text: word, screenNormalizedBox: screenBox, prominence: prom))
                }
                if allMapped, !samples.isEmpty {
                    let splitLines = Self.splitWordSamplesIntoLines(
                        samples,
                        confidence: chosen.confidence,
                        screenIndex: screen.screenIndex,
                        screenOutputRect: screen.outputRect,
                        screenSourceRect: screen.sourceRect,
                        visualProfile: visualProfile
                    )
                    let stayedIntactSingleLine = splitLines.count == 1
                        && splitLines[0].text.split(whereSeparator: \.isWhitespace).count == samples.count
                    if stayedIntactSingleLine {
                        let intact = splitLines[0]
                        lines.append(
                            RBRecognizedLine(
                                text: intact.text,
                                confidence: intact.confidence,
                                screenNormalizedBox: observationScreenBox,
                                screenIndex: intact.screenIndex,
                                screenOutputRect: intact.screenOutputRect,
                                screenSourceRect: intact.screenSourceRect,
                                foregroundProminence: intact.foregroundProminence,
                                alternativeTexts: alternativeTexts
                            )
                        )
                    } else {
                        // Preserve exact per-word horizontal bounds while keeping observation line height when co-linear.
                        let adjusted: [RBRecognizedLine] = splitLines.map { sub in
                            let sb = sub.screenNormalizedBox
                            if abs(sb.midY - observationScreenBox.midY) <= observationScreenBox.height * 0.45 {
                                let mergedBox = CGRect(
                                    x: sb.minX,
                                    y: min(sb.minY, observationScreenBox.minY),
                                    width: sb.width,
                                    height: max(sb.maxY, observationScreenBox.maxY) - min(sb.minY, observationScreenBox.minY)
                                )
                                return RBRecognizedLine(
                                    text: sub.text,
                                    confidence: sub.confidence,
                                    screenNormalizedBox: mergedBox,
                                    screenIndex: sub.screenIndex,
                                    screenOutputRect: sub.screenOutputRect,
                                    screenSourceRect: sub.screenSourceRect,
                                    foregroundProminence: sub.foregroundProminence
                                )
                            }
                            return sub
                        }
                        lines.append(contentsOf: adjusted)
                    }
                    continue
                }
            }

            let screenTopLeftBox = observationScreenBox
            let prominence = rgbGrid?.sampleProminence(
                screenBox: screenTopLeftBox,
                screen: screen,
                visualProfile: visualProfile
            ) ?? .full
            // Drop very dim low-contrast background watermark fragments (e.g. dark wallpaper logos "SMASH" / ",Bros").
            if prominence.isDimBackgroundWatermark {
                continue
            }
            lines.append(
                RBRecognizedLine(
                    text: text,
                    confidence: chosen.confidence,
                    screenNormalizedBox: screenTopLeftBox,
                    screenIndex: screen.screenIndex,
                    screenOutputRect: screen.outputRect,
                    screenSourceRect: screen.sourceRect,
                    foregroundProminence: prominence.normalized,
                    alternativeTexts: alternativeTexts
                )
            )
        }
        return lines
    }

    private static func whitespaceWordRanges(in text: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            while idx < text.endIndex, text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            let start = idx
            while idx < text.endIndex, !text[idx].isWhitespace {
                idx = text.index(after: idx)
            }
            if start < idx {
                ranges.append(start..<idx)
            }
        }
        return ranges
    }

    private static func isTrailingNumericOrCorruptedScoreToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;()[]{}"))
        guard trimmed.count >= 4 else { return false }
        let digitCount = trimmed.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
        if digitCount == trimmed.count {
            return true
        }
        // Corrupted score digits (e.g. "o00000001000t", "000000I000") have >= 4 digits dominating the token.
        if digitCount >= 4 && Double(digitCount) / Double(trimmed.count) >= 0.65 {
            return true
        }
        // Corrupted HUD fraction counter ("1e0/0c0", "020/020").
        if trimmed.contains("/") && digitCount >= 2 && trimmed.count <= 11 {
            return true
        }
        return false
    }

    private static func isAllCapsSingleWord(_ token: String) -> Bool {
        let letters = token.filter { $0.isLetter && $0.isASCII }
        return letters.count >= 2 && letters.allSatisfy(\.isUppercase) && token.count <= 10
    }

    private static let settingKeyWords: Set<String> = [
        "level", "difficulty", "time", "stock", "sound", "mode", "speed", "damage", "handicap", "cpu",
    ]
    private static let knownSelectorWords: Set<String> = [
        "easy", "normal", "hard", "very", "beginner", "expert",
        "on", "off", "yes", "no", "auto", "manual", "fast", "slow", "stereo", "mono",
    ]
    private static let allowedUILeadingPrefixes: Set<String> = [
        "press", "hold", "push", "tap", "hit", "use", "start", "select",
        "play", "enter", "open", "choose", "total", "save", "load", "quit",
        "exit", "new", "main", "bonus", "training", "stage", "player", "mode", "1p", "vs",
    ]
    private static let knownMenuCommandTails: Set<String> = [
        "vs mode", "1p mode", "1p game", "option", "options", "data", "back",
    ]

    private static func cleanedSelectorWord(_ raw: String) -> String? {
        let stripped = raw.trimmingCharacters(in: CharacterSet(charactersIn: "-<>◀▶◄►«»|[]·: "))
        guard !stripped.isEmpty, knownSelectorWords.contains(stripped.lowercased()) else {
            return nil
        }
        return stripped
    }

    private static func isSettingArrowNoiseToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2 else { return false }
        let lower = trimmed.lowercased()
        if ["a", "a-", "i", "l"].contains(lower) {
            return true
        }
        let noiseChars = Set("-<>◀▶◄►«»4|·:/~*")
        return trimmed.allSatisfy { noiseChars.contains($0) }
    }

    private static let legitimateShortColonSettingValues: Set<String> = [
        "on", "no", "1p", "2p", "3p", "4p", "vs", "ok", "up", "hi", "lo", "ex", "pc", "ai", "2d", "3d",
    ]

    private static func isTrailingSettingIconNoise(prefix: [WordBoxSample], trailing: String) -> Bool {
        guard !prefix.isEmpty, prefix.count <= 2 else { return false }
        let prefixJoined = prefix.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefixJoined.hasSuffix(":") || prefixJoined.hasSuffix("：") else { return false }
        let body = prefixJoined.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyLetters = body.filter(\.isLetter)
        guard bodyLetters.count >= 3, bodyLetters.allSatisfy({ $0.isASCII && $0.isUppercase }) else {
            return false
        }
        let cleaned = trailing.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 8 else { return false }
        let lower = cleaned.lowercased()
        if legitimateShortColonSettingValues.contains(lower) {
            return false
        }
        let iconOrNoiseChars = Set("<>•●▪▫○◆◇@*_~^-+=|/\\!?ocOlIxi'\"`")
        guard cleaned.allSatisfy({ $0.isNumber || iconOrNoiseChars.contains($0) }) else {
            return false
        }
        if cleaned.count <= 2 {
            return true
        }
        // Longer multi-char tails (e.g. "i•••'I" from life/stock spheres) must contain at least one symbol/glyph.
        return cleaned.contains(where: { !"ocOlIxi".contains($0) && !$0.isNumber })
    }

    /// Pure testable helper splitting a multi-word Vision observation using exact per-word bounding boxes
    /// and clean-frame pixel prominence:
    /// 1. Drops dim decorative background watermark words fused onto bright foreground labels
    ///    (`OPTION Smash P` -> `OPTION`, `Se VS uper Mode` -> `VS Mode`).
    /// 2. Splits words separated by wide inter-cell / inter-column gaps (`YOSHI  KIRBY  FOX`).
    /// 3. Isolates labels from trailing numeric/corrupted score counters (`Total High Score` | `00000001000`)
    ///    and trailing life/stock icon noise after ALL-CAPS setting keys (`STOCK : <` -> `STOCK :`).
    public static func splitWordSamplesIntoLines(
        _ samples: [WordBoxSample],
        confidence: Float,
        screenIndex: Int,
        screenOutputRect: CGRect,
        screenSourceRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        visualProfile: RBTranslationVisualProfile = .textured3D
    ) -> [RBRecognizedLine] {
        guard !samples.isEmpty else { return [] }

        // 1. Separate bright foreground words from dim low-contrast background watermark words.
        //    Relative sibling-contrast stripping applies strictly on `.textured3D` (3D/collage menus
        //    such as Smash Bros `OPTION Smash P`), preserving shaded 2D retro glyphs intact.
        let maxContrast = samples.map(\.prominence.contrastSpan).max() ?? 255
        let filtered: [WordBoxSample] = samples.filter { sample in
            if sample.prominence.isDimBackgroundWatermark {
                return false
            }
            if visualProfile == .textured3D && maxContrast >= 120 {
                let isDimSibling = (sample.prominence.p95MaxChannel < 118
                    && Double(sample.prominence.contrastSpan) < Double(maxContrast) * 0.52)
                    || (maxContrast >= 135
                        && sample.prominence.p95MaxChannel < 138
                        && Double(sample.prominence.contrastSpan) < Double(maxContrast) * 0.56)
                if isDimSibling {
                    return false
                }
            }
            return true
        }
        guard !filtered.isEmpty else { return [] }

        // 2. Partition into horizontally contiguous sub-lines ONLY when word gaps genuinely indicate
        //    distinct grid cells/columns (`YOSHI  KIRBY  FOX`) or key:value pairs (`LEVEL : EASY`).
        //    Tight vertical tolerance (`sameObservationRow`) also prevents Y-adjacent tight retro
        //    dialogue lines from stealing words across rows (`Y Button` + `letter`).
        var groups: [[WordBoxSample]] = [[filtered[0]]]
        for word in filtered.dropFirst() {
            let currentGroup = groups[groups.count - 1]
            guard let prev = currentGroup.last else {
                groups.append([word])
                continue
            }
            let prevGroupPrevText = currentGroup.count >= 2 ? currentGroup[currentGroup.count - 2].text : nil
            let pb = prev.screenNormalizedBox
            let nb = word.screenNormalizedBox
            let minH = min(pb.height, nb.height)
            let maxH = max(pb.height, nb.height)
            let avgH = (pb.height + nb.height) * 0.5
            let gapX = nb.minX - pb.maxX
            let bothShortAllCaps = isAllCapsSingleWord(prev.text) && isAllCapsSingleWord(word.text)
            let isKnownCapsCompound: Bool = {
                guard bothShortAllCaps else { return false }
                let pair = "\(prev.text.lowercased()) \(word.text.lowercased())"
                return [
                    "1p mode", "vs mode", "new game", "high score", "total high", "time attack",
                    "stage select", "mode select", "world map", "player select", "press start",
                    "game over", "story mode", "action mode", "1p game", "training mode",
                ].contains(pair)
            }()
            let proseGapThreshold: CGFloat
            if word.text.first?.isLowercase == true && prev.text.last.map({ ".:!?".contains($0) }) != true {
                proseGapThreshold = max(avgH * 2.55, 0.088)
            } else if visualProfile == .retroPixel2D {
                proseGapThreshold = max(avgH * 2.50, 0.080)
            } else {
                proseGapThreshold = max(avgH * 2.10, 0.068)
            }
            let splitGap: CGFloat
            if isKnownCapsCompound {
                splitGap = max(avgH * 2.50, 0.088)
            } else if bothShortAllCaps {
                splitGap = max(avgH * 0.85, 0.024)
            } else {
                splitGap = proseGapThreshold
            }
            let isKeyValueColonSplit = (prev.text.hasSuffix(":")
                || prev.text.hasSuffix("：")
                || ((prev.text == ":" || prev.text == "：" || prev.text == "·")
                    && (prevGroupPrevText.map(isAllCapsSingleWord) ?? false)))
                && gapX > avgH * 0.50
            let wordTrim = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let isStandalonePunctuationToken = wordTrim.count == 1
                && "!.:;,·".contains(wordTrim)
            if isStandalonePunctuationToken && gapX > avgH * 0.45 {
                // Never glue a far-off trailing punctuation speck left over from a stripped watermark ("OPTION" ... "!").
                continue
            }
            let verticalOverlap = min(pb.maxY, nb.maxY) - max(pb.minY, nb.minY)
            let horizontallyAdvancing = nb.minX >= pb.minX - maxH * 0.25
            let sameObservationRow = horizontallyAdvancing
                && minH > 0
                && verticalOverlap >= minH * 0.42
                && abs(pb.midY - nb.midY) <= maxH * 0.58
            if isKeyValueColonSplit && isTrailingSettingIconNoise(prefix: currentGroup, trailing: word.text) {
                continue
            }
            if !sameObservationRow || isKeyValueColonSplit || gapX > splitGap || gapX < -maxH * 0.65 {
                groups.append([word])
            } else {
                groups[groups.count - 1].append(word)
            }
        }

        // 2b. Separate ALL-CAPS colon setting keys (`LEVEL: a -EASY`) from selector values cleanly,
        //     dropping intermediate triangle/arrow OCR specks between `:` and the selector value.
        var separatedSettingGroups: [[WordBoxSample]] = []
        separatedSettingGroups.reserveCapacity(groups.count)
        for group in groups {
            var didSplit = false
            if group.count >= 2 {
                let firstTrim = group[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
                let firstCore = firstTrim.trimmingCharacters(in: CharacterSet(charactersIn: ":：·-"))
                var colonIdx: Int?
                if isAllCapsSingleWord(firstCore), settingKeyWords.contains(firstCore.lowercased()) {
                    if firstTrim.hasSuffix(":") || firstTrim.hasSuffix("：") {
                        colonIdx = 0
                    } else if group[1].text == ":" || group[1].text == "：" || group[1].text == "·" {
                        colonIdx = 1
                    }
                }
                if let cIdx = colonIdx, cIdx + 1 < group.count {
                    if let selIdx = ((cIdx + 1)..<group.count).first(where: { cleanedSelectorWord(group[$0].text) != nil }) {
                        let betweenNoiseOK = ((cIdx + 1)..<selIdx).allSatisfy { isSettingArrowNoiseToken(group[$0].text) }
                        if betweenNoiseOK {
                            separatedSettingGroups.append(Array(group[0...cIdx]))
                            var valueSamples: [WordBoxSample] = []
                            for sample in group[selIdx...] {
                                if let cleanVal = cleanedSelectorWord(sample.text) {
                                    valueSamples.append(
                                        WordBoxSample(
                                            text: cleanVal,
                                            screenNormalizedBox: sample.screenNormalizedBox,
                                            prominence: sample.prominence
                                        )
                                    )
                                } else if !isSettingArrowNoiseToken(sample.text) {
                                    valueSamples.append(sample)
                                }
                            }
                            if !valueSamples.isEmpty {
                                separatedSettingGroups.append(valueSamples)
                            }
                            didSplit = true
                        }
                    }
                }
            }
            if !didSplit {
                separatedSettingGroups.append(group)
            }
        }

        // 3. Strip trailing numeric / corrupted score counters (`Total High Score 00000001000` -> `Total High Score`)
        //    and trailing icon/digit noise on colon-terminated setting labels (`STOCK : <` -> `STOCK :`)
        //    so original crisp score digits and life icons remain completely uncovered and untouched.
        var output: [RBRecognizedLine] = []
        output.reserveCapacity(separatedSettingGroups.count)
        for var group in separatedSettingGroups {
            if visualProfile == .textured3D, group.count >= 2 {
                let tailCounts = group.count >= 3 ? [2, 1] : [1]
                for tailCount in tailCounts {
                    guard group.count > tailCount else { continue }
                    let leadingCount = group.count - tailCount
                    guard leadingCount >= 1, leadingCount <= 2 else { continue }
                    let tailLower = group.suffix(tailCount).map(\.text).joined(separator: " ").lowercased()
                    guard knownMenuCommandTails.contains(tailLower) else { continue }
                    let allLeadingWatermarks = group.prefix(leadingCount).allSatisfy { sample in
                        let trim = sample.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanLower = trim.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}«»-")).lowercased()
                        guard trim.count >= 1 && trim.count <= 10 else { return false }
                        let hasLower = trim.contains { $0.isASCII && $0.isLetter && $0.isLowercase }
                        return hasLower && !allowedUILeadingPrefixes.contains(cleanLower)
                    }
                    if allLeadingWatermarks {
                        group.removeFirst(leadingCount)
                        break
                    }
                }
            }
            while group.count >= 2, let last = group.last {
                let prefixSamples = Array(group.dropLast())
                if isTrailingSettingIconNoise(prefix: prefixSamples, trailing: last.text) {
                    group.removeLast()
                    continue
                }
                if isTrailingNumericOrCorruptedScoreToken(last.text) {
                    let prefixText = prefixSamples.map(\.text).joined(separator: " ")
                    let prefixLetters = prefixText.filter(\.isLetter).count
                    if prefixLetters >= 4 && !prefixText.contains(where: { ".!?".contains($0) }) {
                        group.removeLast()
                        continue
                    }
                }
                break
            }
            guard let first = group.first else { continue }
            var unionBox = first.screenNormalizedBox
            var promSum = first.prominence.normalized
            for w in group.dropFirst() {
                unionBox = unionBox.union(w.screenNormalizedBox)
                promSum += w.prominence.normalized
            }
            let combined = group.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else { continue }
            output.append(
                RBRecognizedLine(
                    text: combined,
                    confidence: confidence,
                    screenNormalizedBox: unionBox,
                    screenIndex: screenIndex,
                    screenOutputRect: screenOutputRect,
                    screenSourceRect: screenSourceRect,
                    foregroundProminence: promSum / Float(group.count)
                )
            )
        }
        return output
    }

    /// Compares up to 3 Apple Vision OCR candidates for the same bounding box and selects the
    /// structurally cleanest reading (rejecting mid-word case corruption such as `StarART` or `nEt`,
    /// embedded digits, or button-letter-to-digit confusion when a cleaner sibling candidate exists).
    public static func selectBestCandidate(from candidates: [VNRecognizedText]) -> VNRecognizedText? {
        guard let first = candidates.first else { return nil }
        guard candidates.count > 1 else { return first }
        let ranked = candidates.map { ($0.string, $0.confidence) }
        let bestIdx = selectBestCandidateIndex(from: ranked)
        return candidates[min(max(bestIdx, 0), candidates.count - 1)]
    }

    /// Pure testable helper ranking `(text, confidence)` OCR hypotheses.
    public static func selectBestCandidateIndex(from candidates: [(text: String, confidence: Float)]) -> Int {
        guard candidates.count > 1 else { return 0 }
        var bestIdx = 0
        var bestScore = -Double.greatestFiniteMagnitude
        for (idx, item) in candidates.enumerated() {
            let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var score = structuralOCRQualityScore(text: trimmed, confidence: item.confidence)
            // Tiny tie-breaker preserving Vision's primary hypothesis when scores are equivalent.
            if idx == 0 {
                score += 0.015
            }
            if score > bestScore {
                bestScore = score
                bestIdx = idx
            }
        }
        return bestIdx
    }

    /// Thread-safe orthographic & structural OCR quality score in `[0.0, 1.0]` combining Vision
    /// confidence with generic corruption signals (internal mixed-case mutations like `StarART`/`nEt`,
    /// embedded digits inside lowercase words, vowel-starved non-acronym tokens, and gibberish).
    public static func structuralOCRQualityScore(
        text: String,
        confidence: Float,
        languageCode: String? = nil
    ) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0.0 }
        var score = Double(min(max(confidence, 0.0), 1.0))

        if RBTranslationTextGrouper.isLikelyOCRGibberish(trimmed) {
            score -= 0.45
        }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return max(0.0, score) }

        let lowercaseProseWordCount = tokens.reduce(into: 0) { count, tok in
            let lowerCount = tok.filter { $0.isASCII && $0.isLetter && $0.isLowercase }.count
            if lowerCount >= 2 { count += 1 }
        }

        var anomalousTokens = 0
        var severeCorruptTokens = 0
        var buttonDigitConfusion = false
        if hasLeadingStrayPunctuationPhrase(trimmed) {
            severeCorruptTokens += 1
        }
        if tokens.count == 1 && trimmed.hasSuffix("-") && !trimmed.hasSuffix("--") {
            severeCorruptTokens += 1
        }
        for (idx, rawToken) in tokens.enumerated() {
            // Detect controller button confusion BEFORE stripping punctuation ("Press ! Button", "Press 1 Button").
            let rawSlot = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if buttonConfusionGlyphs.contains(rawSlot) {
                let prevLower = idx > 0 ? tokens[idx - 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                let nextLower = idx + 1 < tokens.count ? tokens[idx + 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                if buttonSlotVerbs.contains(prevLower) && nextLower == "button" {
                    buttonDigitConfusion = true
                }
            }

            // Leading stray punctuation glued directly to a word (",Oros", ";foo") is a watermark/OCR artifact.
            if hasLeadingStrayPunctuation(rawToken) {
                severeCorruptTokens += 1
                continue
            }
            let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            guard !cleaned.isEmpty else { continue }

            if hasUnexpectedExtendedLatinDiacritic(cleaned, expectedLanguage: languageCode) {
                severeCorruptTokens += 1
            } else if isDigitForVerbProseArtifact(at: idx, in: tokens) {
                severeCorruptTokens += 1
            } else if hasTrailingSlashArtifact(rawToken)
                || hasLowercaseDigitCorruption(cleaned)
                || hasApostropheDigitCorruption(rawToken)
            {
                severeCorruptTokens += 1
            } else if isLeadingZeroProseArtifact(at: idx, in: tokens) {
                severeCorruptTokens += 1
            } else if hasSuspiciousInternalCasing(cleaned) {
                anomalousTokens += 1
            } else if isVowelStarvedNonAcronym(cleaned) {
                anomalousTokens += 1
            } else if hasEmbeddedDigitOrNoise(cleaned) {
                anomalousTokens += 1
            } else if lowercaseProseWordCount >= 2 {
                let asciiLetters = cleaned.filter { $0.isASCII && $0.isLetter }
                if asciiLetters.count >= 3,
                   asciiLetters.count <= 5,
                   asciiLetters.allSatisfy(\.isUppercase)
                {
                    let prevClean = idx > 0
                        ? tokens[idx - 1].trimmingCharacters(in: .punctuationCharacters).lowercased()
                        : ""
                    if !knownProseAcronymsAndButtons.contains(asciiLetters.lowercased())
                        && !standaloneHonorificWords.contains(prevClean)
                    {
                        anomalousTokens += 1
                    }
                }
            }
        }

        // Penalize background-logo collision fragments ("OPTION Smash P" = ALL-CAPS command + Title-Case logo + stray letter).
        if hasLogoCollisionSignature(tokens: tokens) {
            severeCorruptTokens += 1
        }

        if severeCorruptTokens > 0 {
            score -= min(0.75, 0.36 * Double(severeCorruptTokens))
        }
        if anomalousTokens > 0 {
            let ratio = Double(anomalousTokens) / Double(tokens.count)
            score -= min(0.55, 0.16 * Double(anomalousTokens) + ratio * 0.25)
        }
        if buttonDigitConfusion {
            score -= 0.22
        }
        // Slight reward when a clean uppercase controller button letter sits before "Button".
        for idx in 0..<max(0, tokens.count - 1) {
            let curr = tokens[idx].trimmingCharacters(in: .punctuationCharacters)
            let next = tokens[idx + 1].trimmingCharacters(in: .punctuationCharacters).lowercased()
            if controllerButtonLetters.contains(curr) && next == "button" {
                score += 0.06
            }
        }

        return min(max(score, 0.0), 1.0)
    }

    /// Evaluates real on-device orthographic cleanliness on `@MainActor` using Apple's public
    /// `UITextChecker` (offline, zero network, all iOS languages) while strictly preserving proper
    /// nouns (capitalized names like `Tanzra`/`Fillmore`/`Nintendo`), acronyms (`HP`/`START`/`3DS`),
    /// numbers, button names, and non-Latin scripts.
    @MainActor
    public static func evaluateSpellQualityOnMain(
        texts: [String],
        languageCode: String?
    ) -> [Double] {
        evaluateSpellDiagnosticsOnMain(texts: texts, languageCode: languageCode).map(\.score)
    }

    /// Returns detailed per-text orthographic diagnostics on `@MainActor` so callers can distinguish
    /// clean prose from severe localized corruption (`"goosencefitten"`, `"o00000001000t"`, `"1e0/0c0"`,
    /// `"Naz"`, `",Oros"`, `"Se VS uper"`) without diluting long sentences.
    @MainActor
    public static func evaluateSpellDiagnosticsOnMain(
        texts: [String],
        languageCode: String?,
        visualProfile: RBTranslationVisualProfile = .textured3D
    ) -> [SpellDiagnostics] {
        guard !texts.isEmpty else { return [] }
        guard let languageCode, !nonLatinGameCodes.contains(languageCode) else {
            return [SpellDiagnostics](repeating: .clean, count: texts.count)
        }
        let available = UITextChecker.availableLanguages
        let primary = languageCode.lowercased().split(separator: "-").first.map(String.init) ?? languageCode.lowercased()
        guard let checkerLang = available.first(where: {
            $0.lowercased() == languageCode.lowercased()
                || $0.lowercased().hasPrefix(primary + "_")
                || $0.lowercased().hasPrefix(primary + "-")
                || $0.lowercased() == primary
        }) else {
            return [SpellDiagnostics](repeating: .clean, count: texts.count)
        }

        let checker = UITextChecker()
        return texts.map { text in
            spellDiagnostics(for: text, checker: checker, language: checkerLang, visualProfile: visualProfile)
        }
    }

    /// Returns true when `text` is a standalone single-word ALL-CAPS ASCII banner (`>= 4` letters,
    /// e.g. `"FILLMORE"`, `"HYRULE"`, `"MIDGAR"`, `"KASANDORA"`) whose lowercased form is NOT a
    /// common source-language dictionary word in `UITextChecker` (unlike `"CONTINUE"`, `"FIGHT"`,
    /// `"READY!"`, `"PAUSE"`, `"EXPERT"`, `"OPTIONS"`, which ARE common words and still translate).
    @MainActor
    public static func isUnknownAllCapsProperNounOnMain(
        _ text: String,
        languageCode: String?
    ) -> Bool {
        guard let languageCode, !nonLatinGameCodes.contains(languageCode) else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 22 else { return false }
        // Must be a single whitespace-separated token with no digits, slashes, or hyphens ("ACT-1" still translates).
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNumber || $0 == "-" || $0 == "/" }) else {
            return false
        }
        let core = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
        guard core.count >= 3, core.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }) else {
            return false
        }

        let available = UITextChecker.availableLanguages
        let primary = languageCode.lowercased().split(separator: "-").first.map(String.init) ?? languageCode.lowercased()
        guard let checkerLang = available.first(where: {
            $0.lowercased() == languageCode.lowercased()
                || $0.lowercased().hasPrefix(primary + "_")
                || $0.lowercased().hasPrefix(primary + "-")
                || $0.lowercased() == primary
        }) else {
            return false
        }

        let checker = UITextChecker()
        let lowerWord = core.lowercased()
        let nsWord = lowerWord as NSString
        let bad = checker.rangeOfMisspelledWord(
            in: lowerWord,
            range: NSRange(location: 0, length: nsWord.length),
            startingAt: 0,
            wrap: false,
            language: checkerLang
        )
        return bad.location != NSNotFound
    }

    private static func boundedEditDistance(_ a: String, _ b: String, limit: Int = 3) -> Int {
        let aChars = Array(a.lowercased())
        let bChars = Array(b.lowercased())
        let m = aChars.count
        let n = bChars.count
        if abs(m - n) > limit { return limit + 1 }
        if m == 0 { return n }
        if n == 0 { return m }
        var prev = Array(0...n)
        var curr = [Int](repeating: 0, count: n + 1)
        for i in 1...m {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...n {
                let cost = (aChars[i - 1] == bChars[j - 1]) ? 0 : 1
                let val = min(min(prev[j] + 1, curr[j - 1] + 1), prev[j - 1] + cost)
                curr[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > limit { return limit + 1 }
            swap(&prev, &curr)
        }
        return prev[n]
    }

    @MainActor
    private static func spellDiagnostics(
        for text: String,
        checker: UITextChecker,
        language: String,
        visualProfile: RBTranslationVisualProfile = .textured3D
    ) -> SpellDiagnostics {
        let normalizedInput = RBTranslationTextGrouper.normalizeColloquialInterjections(
            RBTranslationTextGrouper.repairRetroHonorificPossessiveArtifacts(text)
        )
        let tokens = normalizedInput.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return .clean }

        let lowercaseProseWordCount = tokens.reduce(into: 0) { count, tok in
            let lowerCount = tok.filter { $0.isASCII && $0.isLetter && $0.isLowercase }.count
            if lowerCount >= 2 { count += 1 }
        }

        var checkedWords = 0
        var misspelledWords = 0
        var sawTitleCaseSpeakerTag = false
        var consecutiveBad = 0
        var maxConsecutiveBad = 0
        var severeDigitCorruptCount = 0
        var severeLongMisspelledCount = 0
        var minorLongMisspelledCount = 0
        var severeMisspelledTokens: [String] = []
        var minorMisspelledTokens: [String] = []
        var hasLeadingPunctArtifact = hasLeadingStrayPunctuationPhrase(text)

        if tokens.count == 1 {
            let only = tokens[0]
            if only.hasSuffix("-") && !only.hasSuffix("--") {
                hasLeadingPunctArtifact = true
                severeMisspelledTokens.append(only)
            }
        }

        for (idx, rawToken) in tokens.enumerated() {
            // Detect single-glyph controller button confusion before punctuation trimming ("Press ! Button").
            let rawSlot = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if buttonConfusionGlyphs.contains(rawSlot) {
                let prevLower = idx > 0 ? tokens[idx - 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                let nextLower = idx + 1 < tokens.count ? tokens[idx + 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                if buttonSlotVerbs.contains(prevLower) && nextLower == "button" {
                    checkedWords += 1
                    misspelledWords += 1
                    minorMisspelledTokens.append(rawSlot)
                    consecutiveBad += 1
                    if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                    continue
                }
            }

            if hasLeadingStrayPunctuation(rawToken) {
                hasLeadingPunctArtifact = true
                checkedWords += 1
                misspelledWords += 1
                severeMisspelledTokens.append(rawToken)
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                continue
            }
            let trimmed = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–"))
            guard !trimmed.isEmpty else { continue }

            // Catch out-of-alphabet extended Latin OCR glitches (e.g. "wệ") and digit-for-verb artifacts
            // (e.g. "us 90 down") BEFORE the short-word (< 3 char) skip so short corrupted tokens never evade
            // candidate disambiguation or Pass 2 refinement.
            if hasUnexpectedExtendedLatinDiacritic(trimmed, expectedLanguage: language)
                || isDigitForVerbProseArtifact(at: idx, in: tokens)
            {
                checkedWords += 1
                misspelledWords += 1
                severeDigitCorruptCount += 1
                severeMisspelledTokens.append(trimmed)
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                continue
            }

            // Catch localized OCR digit/slash/apostrophe corruption inside prose (e.g. "y00 011 leed",
            // "ACT-/", "1e0/0c0", "o00000001000t", "you'11", "you '11", "l'Il") BEFORE numeric/short skip!
            if hasTrailingSlashArtifact(rawToken)
                || hasLowercaseDigitCorruption(trimmed)
                || hasApostropheDigitCorruption(rawToken)
                || isLeadingZeroProseArtifact(at: idx, in: tokens)
            {
                checkedWords += 1
                misspelledWords += 1
                severeDigitCorruptCount += 1
                severeMisspelledTokens.append(trimmed)
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                continue
            }

            guard trimmed.count >= 3 else {
                consecutiveBad = 0
                continue
            }
            // Skip tokens with digits, slashes, or strictly internal hyphens (codes, years, compound names).
            let hasInternalHyphenOnly = trimmed.contains("-") && !trimmed.hasPrefix("-") && !trimmed.hasSuffix("-")
            if trimmed.contains(where: { $0.isNumber || $0 == "/" }) || hasInternalHyphenOnly {
                consecutiveBad = 0
                continue
            }
            // Detect malformed internal apostrophe OCR corruption (e.g. "po'erder") while allowing valid
            // contractions/elisions ('s, 't, 're, 've, 'll, 'd, 'm, 'n, o'clock, l'/d'/c'/j'/n'/s'/t'/m'/qu').
            let normalizedApos = trimmed.replacingOccurrences(of: "’", with: "'")
            if normalizedApos.contains("'") {
                let lowerApos = normalizedApos.lowercased()
                let isValidEnglishContraction = lowerApos.hasSuffix("'s")
                    || lowerApos.hasSuffix("n't")
                    || lowerApos.hasSuffix("'re")
                    || lowerApos.hasSuffix("'ve")
                    || lowerApos.hasSuffix("'ll")
                    || lowerApos.hasSuffix("'d")
                    || lowerApos.hasSuffix("'m")
                    || lowerApos == "o'clock"
                    || lowerApos.hasPrefix("l'") || lowerApos.hasPrefix("d'")
                    || lowerApos.hasPrefix("c'") || lowerApos.hasPrefix("j'")
                    || lowerApos.hasPrefix("n'") || lowerApos.hasPrefix("s'")
                    || lowerApos.hasPrefix("t'") || lowerApos.hasPrefix("m'")
                    || lowerApos.hasPrefix("qu'")
                if !isValidEnglishContraction && normalizedApos.count >= 4 {
                    let apostropheOnlyLetters = normalizedApos.allSatisfy { $0.isLetter || $0 == "'" }
                    if apostropheOnlyLetters {
                        checkedWords += 1
                        misspelledWords += 1
                        severeLongMisspelledCount += 1
                        severeMisspelledTokens.append(trimmed)
                        consecutiveBad += 1
                        if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                        continue
                    }
                }
            }

            // Strip possessive "'s" before checking base word ("Master's" -> "Master").
            let baseWord: String
            if trimmed.lowercased().hasSuffix("'s") || trimmed.lowercased().hasSuffix("’s") {
                baseWord = String(trimmed.dropLast(2))
            } else {
                baseWord = trimmed
            }
            guard baseWord.count >= 3, baseWord.allSatisfy(\.isLetter) else {
                consecutiveBad = 0
                continue
            }

            let allUpper = baseWord.allSatisfy(\.isUppercase)
            // Keep short ALL-CAPS acronyms/proper tags unchecked inside ALL-CAPS lines or after honorifics
            // ("Sir COO"), while spell-checking misread ALL-CAPS noise inside mixed-case prose ("JOW. all types...").
            let prevCleanWord = idx > 0
                ? tokens[idx - 1].trimmingCharacters(in: .punctuationCharacters).lowercased()
                : ""
            if allUpper && baseWord.count <= 5 {
                let skipShortAllCaps = lowercaseProseWordCount < 2
                    || knownProseAcronymsAndButtons.contains(baseWord.lowercased())
                    || standaloneHonorificWords.contains(prevCleanWord)
                if skipShortAllCaps {
                    consecutiveBad = 0
                    continue
                }
            }

            // Detect Title Case speaker prefixes ("Baigan:", "Rydia:", "Golbez:") and mid-sentence capitalized
            // proper nouns ("Tanzra", "Fillmore", "Mysidia") while still spellchecking consonant-corrupted
            // tokens ("Crstals") and sentence-initial capitalized prose words.
            let startsUpper = baseWord.first?.isUppercase ?? false
            let isTitleCaseSpeakerTag = startsUpper
                && !allUpper
                && !hasSuspiciousInternalCasing(baseWord)
                && !isVowelStarvedNonAcronym(baseWord)
                && !hasDenseConsonantCluster(baseWord)
                && (rawToken.hasSuffix(":") || rawToken.hasSuffix("：")
                    || (idx + 1 < tokens.count && (tokens[idx + 1] == ":" || tokens[idx + 1] == "：")))
            if isTitleCaseSpeakerTag {
                sawTitleCaseSpeakerTag = true
                consecutiveBad = 0
                continue
            }
            let isAfterSentenceBreak: Bool = {
                if idx == 0 { return true }
                let prev = tokens[idx - 1]
                if !prev.contains(where: { $0.isLetter || $0.isNumber }) {
                    return true
                }
                if let last = prev.last, ".!?:\n".contains(last) {
                    return true
                }
                return false
            }()
            let isTwoWordShortSecondTitleWord = tokens.count == 2
                && idx == 1
                && baseWord.count <= 4
                && tokens[0].trimmingCharacters(in: .punctuationCharacters).count <= 4
            // Detect mid-word uppercase OCR casing glitches inside ordinary dictionary words
            // (e.g. `MaJesty`, `BaRon`, `CaPtain`) without flagging real CamelCase brands/compounds
            // (`ActRaiser`, `PlayStation`, `RewindBox`, `McDonald`, `BombRing`).
            let hasMidWordUpperGlitch: Bool = {
                guard startsUpper, !allUpper, baseWord.count >= 5,
                      baseWord.dropFirst().contains(where: { $0.isASCII && $0.isUppercase })
                else {
                    return false
                }
                let lower = baseWord.lowercased()
                if lower.hasPrefix("mc") || lower.hasPrefix("mac") { return false }
                let nsLower = lower as NSString
                let lowerBad = checker.rangeOfMisspelledWord(
                    in: lower,
                    range: NSRange(location: 0, length: nsLower.length),
                    startingAt: 0,
                    wrap: false,
                    language: language
                )
                guard lowerBad.location == NSNotFound else { return false }
                // Exclude valid 2-word PascalCase compounds where both halves are real >= 3-letter words (e.g. PlayStation).
                if let splitIdx = baseWord.dropFirst().firstIndex(where: \.isUppercase) {
                    let left = String(baseWord[..<splitIdx]).lowercased()
                    let right = String(baseWord[splitIdx...]).lowercased()
                    if left.count >= 3 && right.count >= 3 {
                        let leftOk = checker.rangeOfMisspelledWord(in: left, range: NSRange(location: 0, length: (left as NSString).length), startingAt: 0, wrap: false, language: language).location == NSNotFound
                        let rightOk = checker.rangeOfMisspelledWord(in: right, range: NSRange(location: 0, length: (right as NSString).length), startingAt: 0, wrap: false, language: language).location == NSNotFound
                        if leftOk && rightOk { return false }
                    }
                }
                return true
            }()
            if hasMidWordUpperGlitch {
                checkedWords += 1
                misspelledWords += 1
                minorMisspelledTokens.append(baseWord)
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                continue
            }
            if startsUpper
                && !allUpper
                && !isAfterSentenceBreak
                && !hasSuspiciousInternalCasing(baseWord)
                && !isVowelStarvedNonAcronym(baseWord)
                && !hasDenseConsonantCluster(baseWord)
                && !isTwoWordShortSecondTitleWord
            {
                consecutiveBad = 0
                continue
            }

            let probeWord = (allUpper || isTwoWordShortSecondTitleWord) ? baseWord.lowercased() : baseWord
            let nsWord = probeWord as NSString
            let range = NSRange(location: 0, length: nsWord.length)
            let bad = checker.rangeOfMisspelledWord(
                in: probeWord,
                range: range,
                startingAt: 0,
                wrap: false,
                language: language
            )
            checkedWords += 1
            if bad.location != NSNotFound {
                misspelledWords += 1
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                // Distinguish genuinely unrecoverable fused OCR gibberish ("goosencefitten", "scrensch"
                // with no close dictionary guess) from a minor 1-2 character retro pixel-font typo
                // ("recorer" -> "recover", "strensth" -> "strength") inside an otherwise clean sentence.
                if !startsUpper && baseWord.count >= 7 {
                    let guesses = checker.guesses(forWordRange: range, in: probeWord, language: language) ?? []
                    let minDist = guesses.prefix(6).map { boundedEditDistance(probeWord, $0, limit: 3) }.min() ?? 4
                    if (baseWord.count >= 10 && minDist >= 3) || (baseWord.count >= 8 && minDist >= 3 && guesses.isEmpty) {
                        severeLongMisspelledCount += 1
                        severeMisspelledTokens.append(baseWord)
                    } else {
                        minorLongMisspelledCount += 1
                        minorMisspelledTokens.append(baseWord)
                    }
                } else if baseWord.count >= 4 {
                    minorMisspelledTokens.append(baseWord)
                }
            } else {
                consecutiveBad = 0
            }
        }

        let hasLogoCollision = hasLogoCollisionSignature(tokens: tokens)
        let hasForeignFragmentCollision = misspelledWords >= 1
            && tokens.contains(where: { tok in
                let c = tok.trimmingCharacters(in: .punctuationCharacters)
                return c == "Se" || c == "se" || c == "uper" || c == "Oros"
            })
        let isSingleWordSpeakerExclamation = sawTitleCaseSpeakerTag
            && checkedWords == 1
            && misspelledWords == 1
            && severeDigitCorruptCount == 0
            && severeLongMisspelledCount == 0
            && !hasLeadingPunctArtifact
            && minorMisspelledTokens.count == 1
            && minorMisspelledTokens[0].count <= 9
            && !isVowelStarvedNonAcronym(minorMisspelledTokens[0])
            && !hasDenseConsonantCluster(minorMisspelledTokens[0])
        let allCheckedMisspelled = checkedWords > 0
            && misspelledWords == checkedWords
            && !isSingleWordSpeakerExclamation
        // Multiple minor long typos ("recorer ... prosress") or a long typo inside a short <= 4-word
        // fragment stays severe, while a single 1-letter pixel-font typo inside a clean multi-word
        // dialogue (`checkedWords >= 5`, or `>= 4` in `.retroPixel2D`) triggers Pass 2 refinement
        // without hard-deleting the dialogue if Pass 2 keeps the same minor typo.
        let minCleanSentenceWords = (visualProfile == .retroPixel2D) ? 4 : 5
        let minorLongTriggersSevere = minorLongMisspelledCount >= 2
            || (minorLongMisspelledCount >= 1 && checkedWords < minCleanSentenceWords)
            || (minorLongMisspelledCount >= 1 && misspelledWords >= 2 && Double(misspelledWords) / Double(max(1, checkedWords)) >= 0.25)
        if minorLongTriggersSevere {
            severeMisspelledTokens.append(contentsOf: minorMisspelledTokens)
        }
        let hasSevere = severeDigitCorruptCount >= 1
            || severeLongMisspelledCount >= 1
            || minorLongTriggersSevere
            || maxConsecutiveBad >= 2
            || allCheckedMisspelled
            || hasLeadingPunctArtifact
            || hasLogoCollision
            || hasForeignFragmentCollision

        guard checkedWords > 0 || hasSevere else { return .clean }
        var ratio = checkedWords > 0
            ? max(0.0, 1.0 - (Double(misspelledWords) / Double(checkedWords)))
            : 0.25
        if severeDigitCorruptCount >= 2 || allCheckedMisspelled || hasLeadingPunctArtifact {
            ratio = min(ratio, 0.20)
        } else if hasSevere {
            ratio = min(ratio, 0.35)
        } else if minorLongMisspelledCount >= 1 {
            // Mild penalty so Pass 2 localized enhanced ROI still tries to clean up the single typo.
            ratio = min(ratio, 0.65)
        }
        let allMisspelled = severeMisspelledTokens + minorMisspelledTokens.filter { !severeMisspelledTokens.contains($0) }
        return SpellDiagnostics(
            score: ratio,
            checkedWords: checkedWords,
            misspelledWords: misspelledWords,
            hasSevereCorruption: hasSevere,
            severeMisspelledTokens: severeMisspelledTokens,
            allMisspelledTokens: allMisspelled
        )
    }

    /// Disambiguates each line's top-3 Apple Vision hypotheses on `@MainActor` using `UITextChecker`
    /// + `structuralOCRQualityScore` when the primary hypothesis has any misspelled word, button glitch
    /// (`Press ! Button`), or OCR corruption (`JOW.`), picking the cleanest candidate with zero extra OCR cost.
    @MainActor
    public static func resolveBestLineCandidatesOnMain(
        _ lines: [RBRecognizedLine],
        languageCode: String?,
        visualProfile: RBTranslationVisualProfile = .textured3D
    ) -> [RBRecognizedLine] {
        guard !lines.isEmpty else {
            return lines
        }
        guard let languageCode, !nonLatinGameCodes.contains(languageCode) else {
            return lines
        }
        let available = UITextChecker.availableLanguages
        let primaryLang = languageCode.lowercased().split(separator: "-").first.map(String.init) ?? languageCode.lowercased()
        guard let checkerLang = available.first(where: {
            $0.lowercased() == languageCode.lowercased()
                || $0.lowercased().hasPrefix(primaryLang + "_")
                || $0.lowercased().hasPrefix(primaryLang + "-")
                || $0.lowercased() == primaryLang
        }) else {
            return lines
        }

        let checker = UITextChecker()
        return lines.map { line in
            let repairedPrimary = RBTranslationTextGrouper.repairRetroSpacedContractions(line.text)
            let repairedAlts = line.alternativeTexts.map { RBTranslationTextGrouper.repairRetroSpacedContractions($0) }
            let baseNormalized = repairInternalCasingGlitchesOnMain(repairedPrimary, checker: checker, language: checkerLang)
            guard !repairedAlts.isEmpty else {
                guard baseNormalized != line.text else { return line }
                return RBRecognizedLine(
                    text: baseNormalized,
                    confidence: line.confidence,
                    screenNormalizedBox: line.screenNormalizedBox,
                    screenIndex: line.screenIndex,
                    screenOutputRect: line.screenOutputRect,
                    screenSourceRect: line.screenSourceRect,
                    foregroundProminence: line.foregroundProminence,
                    alternativeTexts: line.alternativeTexts
                )
            }
            let primaryDiag = spellDiagnostics(
                for: baseNormalized,
                checker: checker,
                language: checkerLang,
                visualProfile: visualProfile
            )
            let primaryStruct = structuralOCRQualityScore(text: baseNormalized, confidence: line.confidence)
            guard primaryDiag.misspelledWords > 0
                || primaryDiag.hasSevereCorruption
                || primaryStruct < 0.78
                || line.confidence < 0.85
            else {
                guard baseNormalized != line.text else { return line }
                return RBRecognizedLine(
                    text: baseNormalized,
                    confidence: line.confidence,
                    screenNormalizedBox: line.screenNormalizedBox,
                    screenIndex: line.screenIndex,
                    screenOutputRect: line.screenOutputRect,
                    screenSourceRect: line.screenSourceRect,
                    foregroundProminence: line.foregroundProminence,
                    alternativeTexts: line.alternativeTexts
                )
            }

            var bestText = baseNormalized
            var bestDiag = primaryDiag
            var bestStruct = primaryStruct
            let structMargin = (line.confidence < 0.85) ? 0.05 : 0.14
            for alt in repairedAlts {
                let trimmedAlt = repairInternalCasingGlitchesOnMain(
                    alt.trimmingCharacters(in: .whitespacesAndNewlines),
                    checker: checker,
                    language: checkerLang
                )
                guard !trimmedAlt.isEmpty, trimmedAlt != bestText else { continue }
                let altDiag = spellDiagnostics(
                    for: trimmedAlt,
                    checker: checker,
                    language: checkerLang,
                    visualProfile: visualProfile
                )
                let altStruct = structuralOCRQualityScore(text: trimmedAlt, confidence: line.confidence)
                let resolvesSevere = bestDiag.hasSevereCorruption && !altDiag.hasSevereCorruption
                    && altDiag.misspelledWords <= bestDiag.misspelledWords
                let cleanerSpelling = !altDiag.hasSevereCorruption
                    && altDiag.misspelledWords < bestDiag.misspelledWords
                    && altStruct >= primaryStruct - 0.08
                let cleanerStructure = altDiag.misspelledWords == bestDiag.misspelledWords
                    && !altDiag.hasSevereCorruption
                    && altStruct > bestStruct + structMargin
                if resolvesSevere || cleanerSpelling || cleanerStructure {
                    bestText = trimmedAlt
                    bestDiag = altDiag
                    bestStruct = altStruct
                }
            }
            guard bestText != line.text else { return line }
            return RBRecognizedLine(
                text: bestText,
                confidence: line.confidence,
                screenNormalizedBox: line.screenNormalizedBox,
                screenIndex: line.screenIndex,
                screenOutputRect: line.screenOutputRect,
                screenSourceRect: line.screenSourceRect,
                foregroundProminence: line.foregroundProminence,
                alternativeTexts: line.alternativeTexts
            )
        }
    }

    /// Normalizes mid-word uppercase OCR glitches on ordinary dictionary words (`MaJesty` -> `Majesty`,
    /// `BaRon` -> `Baron`) while strictly preserving brands, compounds (`PlayStation`, `ActRaiser`,
    /// `RewindBox`, `BombRing`, `McDonald`, `iPhone`), and ALL-CAPS strings.
    @MainActor
    public static func repairInternalCasingGlitchesOnMain(
        _ text: String,
        checker: UITextChecker,
        language: String
    ) -> String {
        let tokens = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        var changed = false
        let mapped: [String] = tokens.map { raw in
            let trimSet = CharacterSet(charactersIn: ".,!?;:'\"()[]{}")
            guard !raw.isEmpty else { return raw }
            var start = raw.startIndex
            while start < raw.endIndex, raw[start].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
                start = raw.index(after: start)
            }
            var end = raw.endIndex
            while end > start {
                let prev = raw.index(before: end)
                if raw[prev].unicodeScalars.allSatisfy({ trimSet.contains($0) }) {
                    end = prev
                } else {
                    break
                }
            }
            let core = String(raw[start..<end])
            guard core.count >= 5,
                  core.allSatisfy({ $0.isASCII && $0.isLetter }),
                  let first = core.first, first.isUppercase,
                  core.dropFirst().contains(where: \.isLowercase),
                  core.dropFirst().contains(where: \.isUppercase)
            else {
                return raw
            }
            let lower = core.lowercased()
            if lower.hasPrefix("mc") || lower.hasPrefix("mac") {
                return raw
            }
            let nsLower = lower as NSString
            guard checker.rangeOfMisspelledWord(
                in: lower,
                range: NSRange(location: 0, length: nsLower.length),
                startingAt: 0,
                wrap: false,
                language: language
            ).location == NSNotFound else {
                return raw
            }
            if let splitIdx = core.dropFirst().firstIndex(where: \.isUppercase) {
                let left = String(core[..<splitIdx]).lowercased()
                let right = String(core[splitIdx...]).lowercased()
                if left.count >= 3 && right.count >= 3 {
                    let leftOk = checker.rangeOfMisspelledWord(in: left, range: NSRange(location: 0, length: (left as NSString).length), startingAt: 0, wrap: false, language: language).location == NSNotFound
                    let rightOk = checker.rangeOfMisspelledWord(in: right, range: NSRange(location: 0, length: (right as NSString).length), startingAt: 0, wrap: false, language: language).location == NSNotFound
                    if leftOk && rightOk { return raw }
                }
            }
            changed = true
            let fixedCore = String(first) + String(lower.dropFirst())
            return "\(raw[..<start])\(fixedCore)\(raw[end...])"
        }
        return changed ? mapped.joined(separator: " ") : text
    }

    /// Post-translation safety gate executed BEFORE display, BEFORE `cache.store`, and ON `cache.lookup`
    /// so poisoned legacy cache entries (`"goosencefitten"`, `"o00000001000t"`, `"1e0/0c0 comme"`,
    /// `"Mode Se VS uper"`, `"OPTION Smash P"`, `",Oros"`, `", Oros"`) can never be displayed or re-persisted.
    public static func isTranslationOutputTrustworthy(
        source: String,
        translated: String,
        severeSourceTokens: [String] = [],
        minorSourceTokens: [String] = [],
        sourceLanguage: String? = nil,
        targetLanguage: String? = nil
    ) -> Bool {
        let trimmedOut = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedOut.isEmpty else { return false }
        if RBTranslationTextGrouper.isLikelyOCRGibberish(trimmedOut) {
            return false
        }
        if hasLeadingStrayPunctuationPhrase(trimmedOut) {
            return false
        }
        let outTokens = trimmedOut.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !outTokens.isEmpty else { return false }
        if outTokens.count == 1, outTokens[0].hasSuffix("-"), !outTokens[0].hasSuffix("--") {
            return false
        }
        if hasLogoCollisionSignature(tokens: outTokens) {
            return false
        }
        for tok in outTokens {
            if hasLeadingStrayPunctuation(tok) || hasTrailingSlashArtifact(tok) {
                return false
            }
            let cleaned = tok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            if hasLowercaseDigitCorruption(cleaned) || hasApostropheDigitCorruption(tok) {
                return false
            }
            if hasTrailingSingleUppercaseGlitch(cleaned) {
                return false
            }
        }
        let lowerOut = trimmedOut.lowercased()
        let outWordSet = Set(outTokens.map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}")).lowercased()
        })

        // Guard against fused 3D watermark commands ("Mode 1P se mode VS" / "Mode 1P pré mode VS").
        if lowerOut.contains("mode 1p se mode vs") || lowerOut.contains("mode 1p pré mode vs") {
            return false
        }

        // Reject unexpected extended-Latin diacritics (e.g. Vietnamese "wệ" leaked into French/English)
        // and literal digit-for-verb artifacts carried over from OCR ("let us 90 down" -> "90").
        let normTarget = targetLanguage.map { RBTranslationSettings.normalizeLanguageCode($0, allowAuto: false) }
        let normSource = sourceLanguage.map { RBTranslationSettings.normalizeLanguageCode($0, allowAuto: true) }
        if hasUnexpectedExtendedLatinDiacritic(trimmedOut, expectedLanguage: normTarget) {
            return false
        }

        let sourceTokens = source.split(whereSeparator: \.isWhitespace).map(String.init)
        for idx in sourceTokens.indices where isDigitForVerbProseArtifact(at: idx, in: sourceTokens) {
            let badDigit = sourceTokens[idx].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            if !badDigit.isEmpty && outWordSet.contains(badDigit.lowercased()) {
                return false
            }
        }

        // Guard against untranslated English pronoun/word leakage inside French translation ("que we peut").
        let crossLanguage = (normSource == nil || normSource == "auto" || normTarget == nil || normSource != normTarget)
        if crossLanguage && (normTarget == "fr" || normTarget == nil) {
            if outWordSet.contains("we") && outTokens.count >= 3 && (outWordSet.contains("que") || outWordSet.contains("peut") || outWordSet.contains("nous")) {
                return false
            }
        }

        // Reject when any severe OR minor OCR-misspelled token (>= 5 chars, e.g. "rekindy", "recorer",
        // "prosress", "goosencefitten", "Peeple") leaked verbatim into a cross-language translation.
        for badToken in severeSourceTokens where badToken.count >= 6 {
            if lowerOut.contains(badToken.lowercased()) {
                return false
            }
        }
        if crossLanguage {
            let severeSet = Set(severeSourceTokens.map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}")).lowercased()
            })
            for badToken in (severeSourceTokens + minorSourceTokens) {
                let rawBad = badToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
                let cleanBad = rawBad.lowercased()
                guard cleanBad.count >= 5 else { continue }
                let isSevere = severeSet.contains(cleanBad)
                if !isSevere,
                   let firstChar = rawBad.first, firstChar.isUppercase,
                   rawBad.dropFirst().allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase }),
                   !isVowelStarvedNonAcronym(rawBad),
                   !hasDenseConsonantCluster(rawBad)
                {
                    continue
                }
                if outWordSet.contains(cleanBad) || (cleanBad.count >= 7 && lowerOut.contains(cleanBad)) {
                    return false
                }
                // Catch glued speaker-tag OCR corruptions whose first corrupted half leaks into a
                // CamelCase-glued translation token (e.g. source `CreuiSo` -> output `CreuiTant`).
                if rawBad.count >= 6,
                   let splitIdx = rawBad.dropFirst().firstIndex(where: { $0.isASCII && $0.isUppercase })
                {
                    let badPrefix = String(rawBad[..<splitIdx]).lowercased()
                    if badPrefix.count >= 4 {
                        let gluedInOutput = outTokens.contains { outTok in
                            let cleanOut = outTok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
                            guard cleanOut.count > badPrefix.count + 1 else { return false }
                            let outPrefix = String(cleanOut.prefix(badPrefix.count)).lowercased()
                            let nextIdx = cleanOut.index(cleanOut.startIndex, offsetBy: badPrefix.count)
                            return outPrefix == badPrefix && cleanOut[nextIdx].isUppercase
                        }
                        if gluedInOutput {
                            return false
                        }
                    }
                }
            }
        }
        // Also guard cached legacy translations containing known broken OCR tokens even without `severeSourceTokens`.
        for tok in outTokens {
            let cleaned = tok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            if cleaned.count >= 12 && cleaned.allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase }) {
                let srcLower = source.lowercased()
                if srcLower.contains(cleaned) && !["communication", "configuration", "international", "entertainment", "documentation", "multiplication", "administration", "representation", "recommendation", "responsibilities"].contains(cleaned) {
                    // Long ASCII lowercase word copied verbatim from EN source into FR output: check for nonsense cluster.
                    if cleaned.contains("fitten") || hasUnusualConsonantOrSyllableCluster(cleaned) {
                        return false
                    }
                }
            }
        }
        // Multi-speaker truncation guard: if a single segment carried two speaker lines
        // (e.g. "Crew: More incoming! Cecil: Dammit!") and neural MT swallowed the 2nd speaker
        // altogether (dropping the second proper speaker name AND losing the second colon), reject it.
        let srcTrimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if srcTrimmed.count >= 18,
           let firstColon = srcTrimmed.firstIndex(of: ":"),
           firstColon > srcTrimmed.startIndex
        {
            let tailAfterFirst = String(srcTrimmed[srcTrimmed.index(after: firstColon)...])
            if let secondSpeakerRx = try? NSRegularExpression(pattern: #"(?:^|[.!?\n]\s*)([A-Z][a-z]{3,12})\s*:"#) {
                let nsTail = tailAfterFirst as NSString
                if let match = secondSpeakerRx.firstMatch(in: tailAfterFirst, range: NSRange(location: 0, length: nsTail.length)),
                   match.numberOfRanges >= 2
                {
                    let secondSpeakerName = nsTail.substring(with: match.range(at: 1))
                    let genericRoles: Set<String> = ["king", "queen", "crew", "captain", "soldier", "guard", "knight", "elder", "merchant", "villager", "narrator", "voice"]
                    let srcColonCount = srcTrimmed.filter { $0 == ":" || $0 == "：" }.count
                    let outColonCount = trimmedOut.filter { $0 == ":" || $0 == "：" }.count
                    if !genericRoles.contains(secondSpeakerName.lowercased()),
                       !lowerOut.contains(secondSpeakerName.lowercased()),
                       outColonCount < srcColonCount
                    {
                        return false
                    }
                }
            }
        }
        return true
    }

    private static func hasUnusualConsonantOrSyllableCluster(_ word: String) -> Bool {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        var consRun = 0
        for ch in word {
            if vowels.contains(ch) {
                consRun = 0
            } else {
                consRun += 1
                if consRun >= 5 { return true }
            }
        }
        return false
    }

    private static let leadingStrayPunctChars = CharacterSet(charactersIn: ",;\u{201A}\u{201E}")
    private static let knownDotExtensions: Set<String> = [
        "com", "net", "org", "edu", "gov", "io", "jp", "fr", "en", "png", "jpg", "txt", "exe", "rom",
    ]

    public static func hasLeadingStrayPunctuation(_ rawToken: String) -> Bool {
        let trimmed = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, let first = trimmed.unicodeScalars.first else { return false }
        let second = trimmed[trimmed.index(after: trimmed.startIndex)]
        guard second.isLetter else { return false }
        if leadingStrayPunctChars.contains(first) {
            return true
        }
        if first == ".", second.isUppercase {
            let word = String(trimmed.dropFirst()).lowercased()
            if !knownDotExtensions.contains(word) {
                return true
            }
        }
        return false
    }

    public static func hasLeadingStrayPunctuationPhrase(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = tokens.first else { return false }
        if hasLeadingStrayPunctuation(first) {
            return true
        }
        if tokens.count >= 2 && tokens.count <= 3,
           first.count == 1,
           let scalar = first.unicodeScalars.first,
           (leadingStrayPunctChars.contains(scalar) || scalar == ".")
        {
            return tokens[1].contains(where: \.isLetter)
        }
        return false
    }

    private static let extendedLatinAllowedPrimaryCodes: Set<String> = [
        "vi", "pl", "cs", "sk", "tr", "ro", "hu", "lt", "lv", "hr", "sl", "sr", "az", "et",
    ]

    /// Rejects unexpected Latin Extended-A / Extended-B / Latin Extended Additional diacritics
    /// (such as Vietnamese `"wệ"`, `U+1E00...U+1EFF`) when the expected game or target language is
    /// a Western European language (`en`, `fr`, `es`, `de`, `it`, `pt`, `nl`), preventing Vision OCR
    /// cross-script artifacts from leaking into translations.
    public static func hasUnexpectedExtendedLatinDiacritic(_ text: String, expectedLanguage: String?) -> Bool {
        if let expectedLanguage {
            let norm = RBTranslationSettings.normalizeLanguageCode(expectedLanguage, allowAuto: true)
            if norm != "auto" {
                let primary = norm.lowercased().split(separator: "-").first.map(String.init) ?? norm.lowercased()
                if nonLatinGameCodes.contains(norm) || extendedLatinAllowedPrimaryCodes.contains(primary) {
                    return false
                }
            }
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 0x1E00 && v <= 0x1EFF {
                return true
            }
            if v >= 0x0100 && v <= 0x017F {
                if v != 0x0152 && v != 0x0153 && v != 0x0178 { // Allow French Œ / œ / Ÿ
                    return true
                }
            }
            if v >= 0x0180 && v <= 0x024F {
                return true
            }
        }
        return false
    }

    private static let digitVerbLeftWords: Set<String> = [
        "us", "to", "will", "shall", "must", "can", "could", "should", "would",
        "may", "might", "let's", "lets", "i", "we", "you", "they", "he", "she",
        "not", "don't", "dont", "please", "just", "now",
    ]
    private static let digitVerbRightWords: Set<String> = [
        "down", "up", "back", "out", "in", "into", "on", "off", "to", "away",
        "home", "there", "here", "forth", "through", "ahead", "over", "now",
    ]

    private static let digitVerbEndPredecessors: Set<String> = [
        "us", "to", "will", "shall", "must", "can", "could", "should", "would",
        "let's", "lets", "don't", "dont",
    ]
    private static let digitNonVerbTwoBackExclude: Set<String> = [
        "level", "lvl", "lv", "stage", "world", "score", "time", "bonus",
        "hp", "mp", "sp", "xp", "exp", "slot", "floor", "act", "round", "top", "num", "no", "up",
    ]

    /// Detects a short digit token (`"90"` for `"go"`, `"00"` for `"do"`) mistakenly read inside an
    /// English verb slot (e.g. `"let us 90 down to earth"` or line-end `"let us 90"`), while leaving
    /// genuine numeric phrases (`"Find 90 coins"`, `"Level 90"`, `"500 gold"`, `"floor 3/5"`) untouched.
    public static func isDigitForVerbProseArtifact(at index: Int, in tokens: [String]) -> Bool {
        guard index > 0 else { return false }
        let curr = tokens[index].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
        guard curr == "90" || curr == "00" else { return false }
        let prev = tokens[index - 1]
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}:"))
            .lowercased()
        if index + 1 < tokens.count {
            let next = tokens[index + 1]
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}:"))
                .lowercased()
            return digitVerbLeftWords.contains(prev) && digitVerbRightWords.contains(next)
        }
        guard index >= 2, digitVerbEndPredecessors.contains(prev) else {
            return false
        }
        let twoBack = tokens[index - 2]
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}:"))
            .lowercased()
        guard twoBack.count >= 2,
              twoBack.allSatisfy(\.isLetter),
              !digitNonVerbTwoBackExclude.contains(twoBack)
        else {
            return false
        }
        return true
    }

    private static let validSingleLetterFollowers: Set<String> = [
        "press", "hold", "push", "tap", "hit", "use", "button",
        "type", "class", "rank", "stage", "zone", "area", "act", "level", "world",
        "mode", "team", "side", "part", "file", "slot", "plan", "group", "route",
        "phase", "round", "floor", "room", "block", "option", "player", "controller",
        "port", "channel", "track", "disc", "disk", "key", "item", "card", "box",
        "set", "list", "grade", "tier", "section", "chapter", "episode", "series",
    ]

    /// Detects background-logo collisions such as `"OPTION Smash P"` or `"Mode Se VS uper"` where
    /// an ALL-CAPS menu keyword collides with mixed-case logo fragments and a stray single letter.
    private static func hasLogoCollisionSignature(tokens: [String]) -> Bool {
        guard tokens.count >= 3 else { return false }
        let cleaned = tokens.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}")) }
            .filter { !$0.isEmpty }
        guard cleaned.count >= 3 else { return false }

        // Trailing isolated single uppercase letter (e.g. "P" from "Bros!" in "OPTION Smash P")
        // preceded by a mixed-case word and an ALL-CAPS word.
        if let last = cleaned.last,
           last.count == 1,
           last.allSatisfy({ $0.isASCII && $0.isUppercase }),
           cleaned.count >= 3
        {
            let prev = cleaned[cleaned.count - 2]
            let prevLower = prev.lowercased()
            let hasAllCapsSibling = cleaned.dropLast().contains {
                $0.count >= 4 && $0.allSatisfy({ $0.isASCII && $0.isUppercase })
            }
            let prevIsMixedCase = prev.contains(where: \.isUppercase) && prev.contains(where: \.isLowercase)
            if hasAllCapsSibling && prevIsMixedCase && !validSingleLetterFollowers.contains(prevLower) {
                return true
            }
        }

        // Mixed broken fragments like "Mode Se VS uper" (short 2-letter capitalized/lowercase foreign
        // fragment + uppercase "VS" + lowercase clipped word "uper").
        let hasVS = cleaned.contains { $0 == "VS" }
        if hasVS && cleaned.contains(where: { $0 == "uper" || $0 == "Se" }) {
            return true
        }
        return false
    }

    private static let legitimateDigitUnitSuffixes: Set<String> = [
        "st", "nd", "rd", "th", "er", "re", "e",
        "m", "km", "cm", "mm", "g", "kg", "s", "ms", "x", "px",
        "fps", "hz", "kb", "mb", "gb", "pt", "pts", "hp", "mp", "sp", "xp", "lv",
    ]

    /// Detects lowercase-letter + digit OCR corruption (e.g. `y00`, `g0`, `t0`, `0ne`, `1et`, `0f`,
    /// `1e0/0c0`, `o00000001000t`) while preserving ALL-CAPS hardware/game codes (`PS2`, `3DS`, `N64`,
    /// `1UP`, `LV5`), ordinals (`1st`, `2nd`, `3rd`, `4th`), multipliers/versions (`x03`, `v2`, `Lv12`),
    /// and units (`60fps`, `100m`).
    public static func hasLowercaseDigitCorruption(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
        guard trimmed.count >= 2 else { return false }
        if trimmed.contains("/") {
            let parts = trimmed.split(separator: "/").map(String.init)
            if parts.contains(where: { hasLowercaseDigitCorruption($0) }) {
                return true
            }
        }
        var hasLower = false
        var hasDigit = false
        var hasOther = false
        for scalar in trimmed.unicodeScalars {
            if scalar.value >= 0x61 && scalar.value <= 0x7A {
                hasLower = true
            } else if CharacterSet.decimalDigits.contains(scalar) {
                hasDigit = true
            } else if scalar.value >= 0x41 && scalar.value <= 0x5A {
                continue
            } else {
                hasOther = true
            }
        }
        guard hasLower, hasDigit, !hasOther else { return false }
        // Require a digit directly adjacent to a lowercase ASCII letter (catches "y00", "0ne",
        // "1e0", "0c0", "o00000001000t", "wi11", while preserving "1PlayerGame" / "2PlayerMode"
        // where the digit touches only an uppercase letter).
        let scalars = Array(trimmed.unicodeScalars)
        var hasAdjacentLowerDigit = false
        for i in 0..<(scalars.count - 1) {
            let a = scalars[i]
            let b = scalars[i + 1]
            let aLower = a.value >= 0x61 && a.value <= 0x7A
            let bLower = b.value >= 0x61 && b.value <= 0x7A
            let aDigit = CharacterSet.decimalDigits.contains(a)
            let bDigit = CharacterSet.decimalDigits.contains(b)
            if (aLower && bDigit) || (aDigit && bLower) {
                hasAdjacentLowerDigit = true
                break
            }
        }
        guard hasAdjacentLowerDigit else { return false }
        let lower = trimmed.lowercased()
        // Allow standard multiplier / version / level / player / floor codes (`x03`, `v2`, `Lv12`, `p1`).
        if lower.hasPrefix("x") || lower.hasPrefix("v") || lower.hasPrefix("p") || lower.hasPrefix("b") || lower.hasPrefix("f") {
            let rest = lower.dropFirst()
            if !rest.isEmpty && rest.allSatisfy(\.isNumber) {
                return false
            }
        }
        if lower.hasPrefix("lv") {
            let rest = lower.dropFirst(2)
            if !rest.isEmpty && rest.allSatisfy(\.isNumber) {
                return false
            }
        }
        // Allow standard digits + ordinal/unit suffix (`1st`, `2nd`, `100m`, `60fps`, `120hz`, `3x`).
        let digitsPrefix = lower.prefix(while: \.isNumber)
        if !digitsPrefix.isEmpty {
            let suffix = String(lower.dropFirst(digitsPrefix.count))
            if legitimateDigitUnitSuffixes.contains(suffix) {
                return false
            }
        }
        // Allow tightly kerned game numbering suffixes where a clean >= 3-letter word ends with
        // a 1-2 digit positive index (`Bonus1`, `Bonus2`, `Stage1`, `World2`, `Level12`, `Player1`),
        // while keeping zero-substituted endings (`hell0`, `sav0`), short 1-2 letter corruptions
        // (`y00`, `g0`, `t0`, `wi11`), embedded digits (`oe00le`, `1e0/0c0`), and glued scores (`o00000001000t`) rejected.
        let letterPrefix = lower.prefix(while: { $0.isASCII && $0.isLetter })
        if letterPrefix.count >= 3 {
            let digitSuffix = lower.dropFirst(letterPrefix.count)
            if (digitSuffix.count == 1 || digitSuffix.count == 2),
               digitSuffix.allSatisfy(\.isNumber),
               digitSuffix.first != "0"
            {
                return false
            }
        }
        return true
    }

    /// Detects apostrophe+digit OCR corruptions of English contractions (e.g. `you'11`, `'11`,
    /// `we'11`, `I'11`, `l'Il`) while allowing genuine year abbreviations (`in '98`, `'00`) and
    /// numeric notations (`5'11`).
    public static func hasApostropheDigitCorruption(_ rawToken: String) -> Bool {
        let trimmed = rawToken
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}"))
            .replacingOccurrences(of: "’", with: "'")
        guard !trimmed.isEmpty, trimmed.contains("'") else { return false }
        if trimmed == "l'Il" {
            return true
        }
        guard let aposIdx = trimmed.firstIndex(of: "'") else { return false }
        let before = String(trimmed[..<aposIdx])
        let after = String(trimmed[trimmed.index(after: aposIdx)...])
        guard before.isEmpty || before.allSatisfy(\.isLetter) else {
            return false
        }
        return after == "11" || after == "1"
    }

    private static func hasTrailingSlashArtifact(_ rawToken: String) -> Bool {
        rawToken.hasSuffix("-/") || rawToken.hasSuffix("/-") || rawToken.hasSuffix("-|") || rawToken.hasSuffix("|-")
    }

    private static let statLabelPredecessors: Set<String> = [
        "lv", "lvl", "level", "hp", "mp", "sp", "ep", "xp", "exp", "atk", "def", "str", "int",
        "next", "total", "score", "time", "stage", "act", "no", "num", "id", "code", "room",
    ]

    /// Detects a leading-zero multi-digit OCR artifact sandwiched inside alphabetic prose
    /// (e.g. `"y00 011 leed"` where `"will"` was misread as `"011"`), while allowing numeric stat rows.
    private static func isLeadingZeroProseArtifact(at index: Int, in tokens: [String]) -> Bool {
        guard index > 0, index + 1 < tokens.count else { return false }
        let curr = tokens[index].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
        guard curr.count >= 3 && curr.count <= 4,
              curr.hasPrefix("0"),
              curr.allSatisfy(\.isNumber)
        else {
            return false
        }
        let prev = tokens[index - 1].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}:"))
        let next = tokens[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}:"))
        guard !prev.isEmpty, !next.isEmpty else { return false }
        if statLabelPredecessors.contains(prev.lowercased()) {
            return false
        }
        let prevHasLetter = prev.contains(where: \.isLetter)
        let nextHasLowercase = next.contains(where: { $0.isLetter && $0.isLowercase })
        return prevHasLetter && nextHasLowercase
    }

    /// Detects an isolated stray uppercase ASCII glyph glued onto the end of a lowercase word
    /// (e.g. `"CapitaineT"` from a misread `?`) while preserving short acronyms and standard CamelCase names.
    private static func hasTrailingSingleUppercaseGlitch(_ token: String) -> Bool {
        let letters = token.filter { $0.isLetter && $0.isASCII }
        guard letters.count >= 5 else { return false }
        let chars = Array(letters)
        guard let last = chars.last, last.isUppercase else { return false }
        return chars[1..<(chars.count - 1)].allSatisfy(\.isLowercase)
    }

    /// Detects anomalous internal case transitions typical of retro OCR corruption (`StarART`, `nEt`,
    /// `ButtOn`, `aBcD`, `CaptainT`) while allowing legitimate proper names (`iPhone`, `iOS`, `McDonald`, `ActRaiser`).
    public static func hasSuspiciousInternalCasing(_ token: String) -> Bool {
        let letters = token.filter { $0.isLetter && $0.isASCII }
        guard letters.count >= 3 else { return false }
        let chars = Array(letters)
        if hasTrailingSingleUppercaseGlitch(token) {
            return true
        }
        // Lowercase letter followed immediately by 2+ consecutive uppercase letters (`StarART`, `aBC`).
        for i in 0..<(chars.count - 2) {
            if chars[i].isLowercase && chars[i + 1].isUppercase && chars[i + 2].isUppercase {
                return true
            }
        }
        // Starts lowercase with an uppercase letter strictly in the middle of a short 3-4 letter word (`nEt`, `bOt`),
        // excluding Apple product prefixes (`iOS`, `iPad`, `iPhone`).
        if chars.count <= 4 && chars[0].isLowercase && chars[0] != "i" {
            if chars.dropFirst().contains(where: \.isUppercase) {
                return true
            }
        }
        // Multiple uppercase/lowercase oscillations (`aBcDe`, `BuTtOn`) while allowing standard
        // two-word PascalCase names (`ActRaiser`, `PlayStation`, `RewindBox`, `GameCube` = 3 transitions).
        var transitions = 0
        for i in 1..<chars.count {
            if chars[i].isUppercase != chars[i - 1].isUppercase {
                transitions += 1
            }
        }
        return transitions >= 4
    }

    private static func isVowelStarvedNonAcronym(_ token: String) -> Bool {
        let letters = token.filter { $0.isLetter && $0.isASCII }
        guard letters.count >= 4 else { return false }
        // Ignore ALL-CAPS acronyms/codes (`SNES`, `PSX`, `CTRL`, `BGM`).
        if letters.allSatisfy(\.isUppercase) { return false }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y", "A", "E", "I", "O", "U", "Y"]
        return !letters.contains(where: { vowels.contains($0) })
    }

    private static let allowedThreeConsonantOnsets: Set<String> = [
        "str", "spr", "spl", "scr", "skr", "shr", "thr", "sch", "phr", "chr", "chl",
        "khr", "ghr", "sph", "sth", "tch", "scw", "skw", "svj", "dsh", "psh",
    ]

    /// Detects missing-vowel consonant clusters (e.g. `Crstals` or `Crtal` where `y`/`ys` was dropped
    /// from `Crystals`/`Crystal`) while preserving normal English and fantasy proper names (`Crystals`,
    /// `Christmas`, `Strength`, `Schwartz`, `Cecil`, `Baron`, `Mysidians`).
    public static func hasDenseConsonantCluster(_ token: String) -> Bool {
        let lowerLetters = token.filter { $0.isLetter && $0.isASCII }.lowercased()
        guard lowerLetters.count >= 5 else { return false }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        let chars = Array(lowerLetters)

        // Word-initial 4+ ASCII consonant onset (impossible in English/Latin fantasy names except Germanic `schw-`),
        // OR an impossible 3-consonant word-initial onset (e.g. `crt-` in `Crtal`).
        var leadingConsonants = 0
        for ch in chars {
            if vowels.contains(ch) { break }
            leadingConsonants += 1
        }
        if leadingConsonants >= 4 && !lowerLetters.hasPrefix("schw") {
            return true
        }
        if leadingConsonants == 3 {
            let onset = String(chars[0..<3])
            if !allowedThreeConsonantOnsets.contains(onset) {
                return true
            }
        }

        // Long internal 5+ ASCII consonant run outside standard English suffixes (`ngths`, `ghts`, `rstpl`, etc.).
        var run = 0
        for ch in chars {
            if vowels.contains(ch) {
                run = 0
            } else {
                run += 1
                if run >= 5 && !lowerLetters.contains("ngths") && !lowerLetters.contains("ghts") && !lowerLetters.contains("rthpl") && !lowerLetters.contains("ndst") {
                    return true
                }
            }
        }
        return false
    }

    private static func hasEmbeddedDigitOrNoise(_ token: String) -> Bool {
        let scalars = Array(token.unicodeScalars)
        guard scalars.count >= 3 else { return false }
        for i in 1..<(scalars.count - 1) {
            let curr = scalars[i]
            let prev = scalars[i - 1]
            let next = scalars[i + 1]
            let prevLatin = (prev.value >= 0x41 && prev.value <= 0x5A) || (prev.value >= 0x61 && prev.value <= 0x7A)
            let nextLatin = (next.value >= 0x41 && next.value <= 0x5A) || (next.value >= 0x61 && next.value <= 0x7A)
            let anyLower = (prev.value >= 0x61 && prev.value <= 0x7A) || (next.value >= 0x61 && next.value <= 0x7A)
            if CharacterSet.decimalDigits.contains(curr) && prevLatin && nextLatin && anyLower {
                return true
            }
        }
        return false
    }

    private func configureRecognitionLanguages(
        on request: VNRecognizeTextRequest,
        preferredSourceLanguage: String,
        targetLanguage: String,
        installedSourceLanguages: Set<String>,
        sessionDominantLanguage: String?,
        forceNonLatinProbe: Bool = false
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

        if forceNonLatinProbe {
            let nonLatinOrder = ["ja", "zh-Hans", "zh-Hant", "ko", "ru", "ar", "th", "uk"]
            var probeLocales: [String] = []
            for code in nonLatinOrder where installedSourceLanguages.contains(code) {
                for loc in resolveVisionLocales(for: code) where !probeLocales.contains(loc) {
                    probeLocales.append(loc)
                }
            }
            if probeLocales.isEmpty {
                for code in ["ja", "zh-Hans", "zh-Hant", "ko", "ru"] {
                    for loc in resolveVisionLocales(for: code) where !probeLocales.contains(loc) {
                        probeLocales.append(loc)
                    }
                }
            }
            if !probeLocales.isEmpty {
                request.recognitionLanguages = probeLocales
                request.automaticallyDetectsLanguage = false
            } else {
                request.automaticallyDetectsLanguage = true
            }
            return
        }

        if normalized == "auto" {
            // Once the game's dominant source language is firmly confirmed in this session (e.g. "en" or "ja"),
            // focus Vision on that script first without multi-script wildcard overhead (slashing OCR latency
            // and preventing cross-script hallucinations on retro pixel fonts).
            if let sessionLang = sessionDominantLanguage, sessionLang != targetLanguage {
                if Self.nonLatinGameCodes.contains(sessionLang) {
                    var focused = resolveVisionLocales(for: sessionLang)
                    if let en = supported.first(where: { $0.lowercased().hasPrefix("en") }), !focused.contains(en) {
                        focused.append(en)
                    }
                    if !focused.isEmpty {
                        request.recognitionLanguages = focused
                        request.automaticallyDetectsLanguage = false
                        return
                    }
                } else {
                    let focused = resolveVisionLocales(for: sessionLang)
                    if !focused.isEmpty {
                        request.recognitionLanguages = focused
                        request.automaticallyDetectsLanguage = false
                        return
                    }
                }
            }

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
            if primary != "en", let en = supported.first(where: { $0.lowercased().hasPrefix("en") }) {
                matched.append(en)
            }
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = matched
        } else {
            request.automaticallyDetectsLanguage = true
        }
    }

    private static let languageSpecificDiacritics: [String: CharacterSet] = [
        "fr": CharacterSet(charactersIn: "éèêëàâçùûôîïœÉÈÊËÀÂÇÙÛÔÎÏŒ"),
        "es": CharacterSet(charactersIn: "ñáéíóúü¿¡ÑÁÉÍÓÚÜ"),
        "de": CharacterSet(charactersIn: "äöüßÄÖÜ"),
        "pt": CharacterSet(charactersIn: "ãõçáéíóúâêôÃÕÇÁÉÍÓÚÂÊÔ"),
        "it": CharacterSet(charactersIn: "àèéìòùÀÈÉÌÒÙ"),
    ]

    private static func hasTargetSpecificDiacritic(_ text: String, language: String) -> Bool {
        let primary = language.lowercased().split(separator: "-").first.map(String.init) ?? language.lowercased()
        guard let set = languageSpecificDiacritics[primary] else { return false }
        return text.unicodeScalars.contains { set.contains($0) }
    }

    @MainActor
    private static func resolveUITextCheckerLanguage(for languageCode: String) -> String? {
        let available = UITextChecker.availableLanguages
        let primary = languageCode.lowercased().split(separator: "-").first.map(String.init) ?? languageCode.lowercased()
        return available.first(where: {
            $0.lowercased() == languageCode.lowercased()
                || $0.lowercased().hasPrefix(primary + "_")
                || $0.lowercased().hasPrefix(primary + "-")
                || $0.lowercased() == primary
        })
    }

    /// Repairs single-character retro pixel-font OCR misreads on TitleCase proper nouns & speaker tags
    /// (e.g. `"Earon"` -> `"Baron"`, `"Saigan:"` -> `"Baigan:"`) across a batch of texts using Apple's
    /// offline `UITextChecker` dictionary so valid source-language words are never modified.
    @MainActor
    public static func repairSessionProperNounsOnMain(
        _ texts: [String],
        knownProperNouns: Set<String>,
        languageCode: String?
    ) -> [String] {
        guard !knownProperNouns.isEmpty, !texts.isEmpty else { return texts }
        let lang = languageCode ?? "en"
        guard !nonLatinGameCodes.contains(lang),
              let checkerLang = resolveUITextCheckerLanguage(for: lang)
        else {
            return texts
        }
        let checker = UITextChecker()
        return texts.map { text in
            RBTranslationTextGrouper.repairSessionProperNounOCR(
                text,
                knownProperNouns: knownProperNouns,
                isKnownDictionaryWord: { lowerWord in
                    let ns = lowerWord as NSString
                    return checker.rangeOfMisspelledWord(
                        in: lowerWord,
                        range: NSRange(location: 0, length: ns.length),
                        startingAt: 0,
                        wrap: false,
                        language: checkerLang
                    ).location == NSNotFound
                }
            )
        }
    }

    /// Recovers a short standalone single-word UI menu label corrupted by a single retro glyph confusion
    /// (e.g. `"Memo"` misread as `"Meno"` / `"Merno"` -> `"Mémo"`), strictly skipping valid source-language
    /// dictionary words verified on `@MainActor` via `UITextChecker`.
    @MainActor
    public static func lookupFuzzyConfusableUIOnMain(
        text: String,
        sourceLanguage: String?,
        targetLanguage: String,
        context: RBTranslationGlossary.Context
    ) -> String? {
        let lang = sourceLanguage.flatMap {
            let norm = RBTranslationSettings.normalizeLanguageCode($0, allowAuto: true)
            return norm == "auto" ? nil : norm
        } ?? "en"
        guard !nonLatinGameCodes.contains(lang),
              let checkerLang = resolveUITextCheckerLanguage(for: lang)
        else {
            return nil
        }
        let checker = UITextChecker()
        return RBTranslationGlossary.lookupFuzzyConfusableUI(
            text: text,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            context: context,
            isKnownSourceWord: { lowerWord in
                let ns = lowerWord as NSString
                return checker.rangeOfMisspelledWord(
                    in: lowerWord,
                    range: NSRange(location: 0, length: ns.length),
                    startingAt: 0,
                    wrap: false,
                    language: checkerLang
                ).location == NSNotFound
            }
        )
    }

    /// Verifies on `@MainActor` via Apple's offline `UITextChecker` dictionaries whether Latin text
    /// is genuinely already written in `targetLanguage` (e.g. a French game's `"Nouvelle partie"` /
    /// `"Continuer"` / `"Paramètres"`), preventing false cross-language translation on short menus
    /// while NEVER rejecting English menus (`"Beginner Normal Expert"`).
    @MainActor
    public static func isAlreadyInTargetLanguageOnMain(
        texts: [String],
        sourceLanguage: String?,
        targetLanguage: String
    ) -> Bool {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard !nonLatinGameCodes.contains(targetNorm) else { return false }
        if let sourceLanguage {
            let srcNorm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
            if srcNorm == targetNorm { return true }
            if nonLatinGameCodes.contains(srcNorm) { return false }
        }
        guard let targetCheckerLang = resolveUITextCheckerLanguage(for: targetNorm) else {
            return false
        }
        let compareSourceCode = (sourceLanguage.flatMap {
            let n = RBTranslationSettings.normalizeLanguageCode($0, allowAuto: true)
            return (n == "auto" || nonLatinGameCodes.contains(n)) ? nil : n
        }) ?? (targetNorm == "en" ? "fr" : "en")
        guard compareSourceCode != targetNorm,
              let sourceCheckerLang = resolveUITextCheckerLanguage(for: compareSourceCode)
        else {
            return false
        }

        let joined = texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return false }
        let hasDiacritic = hasTargetSpecificDiacritic(joined, language: targetNorm)
        let tokens = joined.split(whereSeparator: \.isWhitespace).map(String.init)
        let checker = UITextChecker()

        func isSpelledValid(_ word: String, language: String) -> Bool {
            let ns = word as NSString
            let bad = checker.rangeOfMisspelledWord(
                in: word,
                range: NSRange(location: 0, length: ns.length),
                startingAt: 0,
                wrap: false,
                language: language
            )
            return bad.location == NSNotFound
        }

        var validTargetOnly = 0
        var validSourceOnly = 0
        var totalValidTarget = 0
        var invalidBoth = 0
        let alphaTokensCount = tokens.reduce(into: 0) { count, rawTok in
            let t = rawTok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–"))
            if t.count >= 3 && t.allSatisfy({ $0.isLetter || $0 == "-" }) {
                count += 1
            }
        }

        for rawTok in tokens {
            let trimmed = rawTok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–"))
            guard trimmed.count >= 3 else { continue }
            guard trimmed.allSatisfy({ $0.isLetter || $0 == "-" }) else { continue }
            // Skip standalone single-word ALL-CAPS acronyms/proper banners (`FILLMORE`, `START`)
            // while checking multi-word ALL-CAPS banners (`MODE DUEL`, `MODE 1 JOUEUR`, `MODE SELECT`).
            if trimmed.allSatisfy({ !$0.isLetter || $0.isUppercase }) && alphaTokensCount <= 1 { continue }

            let lower = trimmed.lowercased()
            let okTarget = isSpelledValid(lower, language: targetCheckerLang) || isSpelledValid(trimmed, language: targetCheckerLang)
            let okSource = isSpelledValid(lower, language: sourceCheckerLang) || isSpelledValid(trimmed, language: sourceCheckerLang)
            if okTarget { totalValidTarget += 1 }
            if okTarget && !okSource {
                validTargetOnly += 1
            } else if okSource && !okTarget {
                validSourceOnly += 1
            } else if !okTarget && !okSource {
                invalidBoth += 1
            }
        }

        let frenchHeadInitialMarkers: Set<String> = [
            "mode", "menu", "niveau", "jeu", "partie", "options", "option", "écran",
        ]
        let nonFrenchTrailingCognates: Set<String> = [
            "select", "start", "stop", "test", "clear", "reset", "save", "load", "on", "off", "up", "down",
        ]
        let firstWordLower = tokens.first?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–"))
            .lowercased() ?? ""
        let hasFrenchHeadBanner = targetNorm == "fr"
            && tokens.count >= 2
            && totalValidTarget >= 2
            && validSourceOnly == 0
            && invalidBoth == 0
            && frenchHeadInitialMarkers.contains(firstWordLower)
            && !tokens.dropFirst().contains { raw in
                let w = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–")).lowercased()
                return nonFrenchTrailingCognates.contains(w)
            }

        guard (validTargetOnly >= 1 || hasFrenchHeadBanner), validSourceOnly == 0, invalidBoth == 0 else {
            return false
        }
        return validTargetOnly >= 2 || totalValidTarget >= 2 || hasDiacritic
    }

    /// Identifies the dominant language of recognized lines using script cues + Apple `NLLanguageRecognizer`.
    public static func detectDominantLanguage(
        from lines: [RBRecognizedLine],
        preferredSourceLanguage: String
    ) -> String? {
        detectDominantLanguage(
            from: lines,
            preferredSourceLanguage: preferredSourceLanguage,
            targetLanguage: nil,
            installedSourceLanguages: [],
            sessionDominantLanguage: nil
        )
    }

    /// Identifies the dominant language from meaningful game text while strongly favoring installed
    /// offline source languages and session language continuity over ambiguous cognate menus
    /// (e.g. `Beginner / Normal / Expert` where `Normal` and `Expert` match French).
    public static func detectDominantLanguage(
        from lines: [RBRecognizedLine],
        preferredSourceLanguage: String,
        targetLanguage: String?,
        installedSourceLanguages: Set<String>,
        sessionDominantLanguage: String? = nil
    ) -> String? {
        let normalizedPref = RBTranslationSettings.normalizeLanguageCode(preferredSourceLanguage, allowAuto: true)
        if normalizedPref != "auto" {
            return normalizedPref
        }

        let meaningfulLines = lines.filter { RBTranslationTextGrouper.isMeaningfulGameText($0.text) }
        let sourceLines = meaningfulLines.isEmpty ? lines : meaningfulLines
        let combined = sourceLines.map(\.text).joined(separator: " ")
        guard !combined.isEmpty else { return sessionDominantLanguage }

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
        let words = combined.split(whereSeparator: \.isWhitespace)

        // 2. Statistical identification via Apple NaturalLanguage.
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

        let targetDiacriticCue = targetNorm.map { hasTargetSpecificDiacritic(combined, language: $0) } ?? false
        let competingThreshold = targetDiacriticCue ? 0.14 : 0.06
        let hasCompetingInstalledForeign = hypotheses.contains {
            installedSourceLanguages.contains($0.code)
                && $0.code != targetNorm
                && $0.prob >= competingThreshold
                && (latinCount == 0 || !Self.nonLatinGameCodes.contains($0.code))
        }

        // Only declare the screen "already in target language" when there is genuine evidence and no
        // competing foreign language hypothesis:
        // - Short cognate menus ("Beginner Normal Expert", "Continue Options") stay translatable, while
        //   unmistakably native target-language screens ("Nouvelle partie Continuer", "Paramètres")
        //   do NOT fall back to "en -> fr".
        let topHypothesis = hypotheses.first
        let topIsTarget = topHypothesis.map { $0.code == targetNorm } ?? false
        let topProb = topHypothesis?.prob ?? 0.0
        let strongTargetProse = words.count >= 4 && combined.count >= 20 && topProb >= 0.93
        let clearTargetDiacriticMenu = targetDiacriticCue && topIsTarget && topProb >= 0.72 && words.count >= 1
        let clearTargetShortMenu = !hasCompetingInstalledForeign
            && topIsTarget
            && topProb >= 0.88
            && words.count >= 2
            && combined.count >= 12
            && (sessionDominantLanguage == nil || sessionDominantLanguage == targetNorm)
        let strongTargetEvidence = !hasCompetingInstalledForeign
            && topIsTarget
            && (strongTargetProse || clearTargetDiacriticMenu || clearTargetShortMenu)

        if strongTargetEvidence, let targetNorm {
            // Even when strong target evidence exists, if the session already established a foreign
            // Latin language (e.g. an English game), require >= 0.97 confidence to flip to targetLang.
            if let sessionLang = sessionDominantLanguage, sessionLang != targetNorm {
                if topProb >= 0.97 && (words.count >= 6 || targetDiacriticCue) {
                    return targetNorm
                }
            } else {
                return targetNorm
            }
        }

        // Keep session-confirmed foreign Latin language on short or cognate menus ("Beginner / Normal / Expert").
        if let sessionLang = sessionDominantLanguage,
           sessionLang != targetNorm,
           latinCount >= 2,
           !Self.nonLatinGameCodes.contains(sessionLang),
           words.count <= 6
        {
            return sessionLang
        }

        // Preserve strong genuine foreign Latin languages (e.g. German/Spanish/Italian) instead of
        // blindly misrouting them to "en" just because only "en" is installed — surface `.modelNotInstalled`
        // for the real language rather than gibberish cross-language translation!
        if let top = topHypothesis,
           top.code != targetNorm,
           top.code != "en",
           !Self.nonLatinGameCodes.contains(top.code),
           !installedSourceLanguages.contains(top.code)
        {
            let enProb = hypotheses.first(where: { $0.code == "en" })?.prob ?? 0.0
            let hasForeignDiacritic = hasTargetSpecificDiacritic(combined, language: top.code)
            let strongForeign = (top.prob >= 0.78 && words.count >= 3 && combined.count >= 16)
                || (hasForeignDiacritic && top.prob >= 0.70 && words.count >= 2)
            if strongForeign && enProb < 0.08 {
                return top.code
            }
        }

        if !installedSourceLanguages.isEmpty {
            if let installedMatch = hypotheses.first(where: {
                installedSourceLanguages.contains($0.code)
                    && $0.code != targetNorm
                    && $0.prob >= 0.08
                    && (latinCount == 0 || !Self.nonLatinGameCodes.contains($0.code))
            }) {
                return installedMatch.code
            }
            if latinCount >= 2 {
                if let sessionLang = sessionDominantLanguage,
                   installedSourceLanguages.contains(sessionLang),
                   sessionLang != targetNorm,
                   !Self.nonLatinGameCodes.contains(sessionLang)
                {
                    return sessionLang
                }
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
            if top.code == targetNorm,
               let sessionLang = sessionDominantLanguage,
               sessionLang != targetNorm,
               words.count <= 6
            {
                return sessionLang
            }
            return top.code
        }
        if hanCount >= 2 { return "zh-Hans" }
        if latinCount >= 2 && targetNorm != "en" { return "en" }
        return sessionDominantLanguage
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
