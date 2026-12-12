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
    public func recognize(
        pixelBuffer: CVPixelBuffer,
        screens: [RBTranslationScreenRegion],
        preferredSourceLanguage: String,
        useFastRecognition: Bool,
        verticallyFlipped: Bool = false,
        targetLanguage: String = "fr",
        installedSourceLanguages: Set<String> = [],
        sessionDominantLanguage: String? = nil,
        localizedSourceROI: CGRect? = nil
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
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
                sessionDominantLanguage: sessionDominantLanguage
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
        localizedSourceROI: CGRect? = nil
    ) -> OCRResult {
        let start = CFAbsoluteTimeGetCurrent()
        let activeScreens = screens.isEmpty ? [.fullScreen] : screens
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
                sessionDominantLanguage: sessionDominantLanguage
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
    /// 2. Applies local luminance contrast stretching (separating retro foreground text from dark/shaded
    ///    backgrounds and reducing drop-shadow interference) + gentle vertical aspect expansion (`1.24×`)
    ///    and high-quality bicubic scaling so wide flat pixel fonts recover crisp standard proportions.
    /// 3. Runs `.accurate` Vision OCR on the small enhanced crop and remaps boxes to screen coordinates.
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

        guard let enhancedCrop = Self.makeContrastEnhancedROICrop(
            from: frame.payload,
            normalizedBufferROI: bufferROI,
            verticallyFlipped: frame.verticallyFlipped
        ) else {
            return OCRResult(lines: [], detectedLanguage: sessionDominantLanguage, elapsedMs: 0, isLocalizedROI: true)
        }

        let orientation = Self.cgImageOrientation(
            forRotationSteps: screen.rotationSteps,
            verticallyFlipped: false
        )
        let handler = VNImageRequestHandler(cgImage: enhancedCrop, orientation: orientation, options: [:])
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
            minimumTextHeightOverride: 0.03
        )

        let remappedLines = rawLines.map { line -> RBRecognizedLine in
            let b = line.screenNormalizedBox
            let mapped = CGRect(
                x: clampedROI.origin.x + b.origin.x * clampedROI.width,
                y: clampedROI.origin.y + b.origin.y * clampedROI.height,
                width: b.width * clampedROI.width,
                height: b.height * clampedROI.height
            ).intersection(unit)
            return RBRecognizedLine(
                text: line.text,
                confidence: line.confidence,
                screenNormalizedBox: mapped.isNull ? clampedROI : mapped,
                screenIndex: screen.screenIndex,
                screenOutputRect: screen.outputRect,
                screenSourceRect: screen.sourceRect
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
    /// using robust p10/p95 luma bounds to separate bright retro text from background/shadows, and
    /// upscales smoothly with a gentle vertical aspect boost (`1.24×`) for wide retro bitmap fonts.
    public static func makeContrastEnhancedROICrop(
        from payload: RBTranslationCapturedFrame.Payload,
        normalizedBufferROI: CGRect,
        verticallyFlipped: Bool = false,
        verticalAspectBoost: CGFloat = 1.24
    ) -> CGImage? {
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
        // wide flat retro glyphs gently vertically (`1.24×`), capped to stay fast (< 50 ms OCR).
        let minTargetH: CGFloat = 180.0
        let maxTargetDim: CGFloat = 768.0
        let rawScale = max(1.0, minTargetH / CGFloat(srcH))
        var dstW = CGFloat(srcW) * rawScale
        var dstH = CGFloat(srcH) * rawScale * max(1.0, min(verticalAspectBoost, 1.40))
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
        let highTarget = max(lowTarget + 1, (total * 96) / 100)
        var acc = 0
        var lowVal = 0
        var highVal = 255
        for v in 0..<256 {
            acc += hist[v]
            if acc >= lowTarget {
                lowVal = v
                break
            }
        }
        acc = 0
        for v in 0..<256 {
            acc += hist[v]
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
        }

        let data = Data(gray)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: outW,
            space: grayCS,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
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
        minimumTextHeightOverride: Float? = nil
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
            sessionDominantLanguage: sessionDominantLanguage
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
            let text = chosen.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var visionBox = observation.boundingBox
            if let charRect = try? chosen.boundingBox(for: chosen.string.startIndex..<chosen.string.endIndex)?.boundingBox,
               charRect.width > 0.001, charRect.height > 0.001
            {
                visionBox = visionBox.union(charRect)
            }
            let localTopLeftBox = RBTranslationTextGrouper.visionToTopLeft(visionBox)
            let screenTopLeftBox: CGRect
            if let sub = screenSubROI {
                screenTopLeftBox = CGRect(
                    x: sub.origin.x + localTopLeftBox.origin.x * sub.width,
                    y: sub.origin.y + localTopLeftBox.origin.y * sub.height,
                    width: localTopLeftBox.width * sub.width,
                    height: localTopLeftBox.height * sub.height
                )
            } else {
                screenTopLeftBox = localTopLeftBox
            }
            lines.append(
                RBRecognizedLine(
                    text: text,
                    confidence: chosen.confidence,
                    screenNormalizedBox: screenTopLeftBox,
                    screenIndex: screen.screenIndex,
                    screenOutputRect: screen.outputRect,
                    screenSourceRect: screen.sourceRect
                )
            )
        }
        return lines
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
    public static func structuralOCRQualityScore(text: String, confidence: Float) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0.0 }
        var score = Double(min(max(confidence, 0.0), 1.0))

        if RBTranslationTextGrouper.isLikelyOCRGibberish(trimmed) {
            score -= 0.45
        }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return max(0.0, score) }

        var anomalousTokens = 0
        var severeCorruptTokens = 0
        var buttonDigitConfusion = false
        for (idx, rawToken) in tokens.enumerated() {
            let cleaned = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            guard !cleaned.isEmpty else { continue }

            if hasTrailingSlashArtifact(rawToken) || hasLowercaseDigitCorruption(cleaned) {
                severeCorruptTokens += 1
            } else if isLeadingZeroProseArtifact(at: idx, in: tokens) {
                severeCorruptTokens += 1
            } else if hasSuspiciousInternalCasing(cleaned) {
                anomalousTokens += 1
            } else if isVowelStarvedNonAcronym(cleaned) {
                anomalousTokens += 1
            } else if hasEmbeddedDigitOrNoise(cleaned) {
                anomalousTokens += 1
            }

            // Detect controller button confusion like "Press 1 Button" vs "Press Y Button" / "Press B Button".
            if cleaned == "1" || cleaned == "0" || cleaned == "8" {
                let prevLower = idx > 0 ? tokens[idx - 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                let nextLower = idx + 1 < tokens.count ? tokens[idx + 1].trimmingCharacters(in: .punctuationCharacters).lowercased() : ""
                if (prevLower == "press" || prevLower == "hold" || prevLower == "push") && nextLower == "button" {
                    buttonDigitConfusion = true
                }
            }
        }

        if severeCorruptTokens > 0 {
            score -= min(0.65, 0.26 * Double(severeCorruptTokens))
        }
        if anomalousTokens > 0 {
            let ratio = Double(anomalousTokens) / Double(tokens.count)
            score -= min(0.55, 0.16 * Double(anomalousTokens) + ratio * 0.25)
        }
        if buttonDigitConfusion {
            score -= 0.16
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
        guard !texts.isEmpty else { return [] }
        guard let languageCode, !nonLatinGameCodes.contains(languageCode) else {
            return [Double](repeating: 1.0, count: texts.count)
        }
        let available = UITextChecker.availableLanguages
        let primary = languageCode.lowercased().split(separator: "-").first.map(String.init) ?? languageCode.lowercased()
        guard let checkerLang = available.first(where: {
            $0.lowercased() == languageCode.lowercased()
                || $0.lowercased().hasPrefix(primary + "_")
                || $0.lowercased().hasPrefix(primary + "-")
                || $0.lowercased() == primary
        }) else {
            return [Double](repeating: 1.0, count: texts.count)
        }

        let checker = UITextChecker()
        return texts.map { text in
            spellCleanlinessRatio(for: text, checker: checker, language: checkerLang)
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
        guard core.count >= 4, core.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }) else {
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

    @MainActor
    private static func spellCleanlinessRatio(
        for text: String,
        checker: UITextChecker,
        language: String
    ) -> Double {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return 1.0 }

        var checkedWords = 0
        var misspelledWords = 0
        var consecutiveBad = 0
        var maxConsecutiveBad = 0
        var severeDigitCorruptCount = 0

        for (idx, rawToken) in tokens.enumerated() {
            let trimmed = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:\"()[]{}▶►•—–"))
            guard !trimmed.isEmpty else { continue }

            // Catch localized OCR digit/slash corruption inside prose (e.g. "y00 011 leed", "ACT-/")
            // BEFORE numeric skip so long sentences can never dilute localized gibberish!
            if hasTrailingSlashArtifact(rawToken)
                || hasLowercaseDigitCorruption(trimmed)
                || isLeadingZeroProseArtifact(at: idx, in: tokens)
            {
                checkedWords += 1
                misspelledWords += 1
                severeDigitCorruptCount += 1
                consecutiveBad += 1
                if consecutiveBad > maxConsecutiveBad { maxConsecutiveBad = consecutiveBad }
                continue
            }

            guard trimmed.count >= 3 else {
                consecutiveBad = 0
                continue
            }
            // Skip tokens with digits, slashes, or hyphens (codes, years, compound names).
            if trimmed.contains(where: { $0.isNumber || $0 == "/" || $0 == "-" }) {
                consecutiveBad = 0
                continue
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
            // Keep short ALL-CAPS acronyms/proper tags unchecked (<= 5 chars like START, ENIX, HUD).
            if allUpper && baseWord.count <= 5 {
                consecutiveBad = 0
                continue
            }

            // Detect mid-sentence capitalized proper nouns (e.g. "Tanzra", "Fillmore", "Quintet", "Nintendo")
            // while still spellchecking sentence-initial capitalized words and lowercase words.
            let startsUpper = baseWord.first?.isUppercase ?? false
            let isAfterSentenceBreak: Bool = {
                if idx == 0 { return true }
                let prev = tokens[idx - 1]
                if let last = prev.last, ".!?:\n".contains(last) {
                    return true
                }
                return false
            }()
            if startsUpper && !allUpper && !isAfterSentenceBreak && !hasSuspiciousInternalCasing(baseWord) {
                consecutiveBad = 0
                continue
            }

            let probeWord = allUpper ? baseWord.lowercased() : baseWord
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
            } else {
                consecutiveBad = 0
            }
        }

        guard checkedWords > 0 else { return 1.0 }
        var ratio = max(0.0, 1.0 - (Double(misspelledWords) / Double(checkedWords)))
        // Never let a long 18-word sentence dilute a localized cluster of corrupted tokens
        // ("y00 011 leed", "Sance tro"): force Pass 2 enhanced ROI and gate severe persistent noise!
        if severeDigitCorruptCount >= 2 {
            ratio = min(ratio, 0.20)
        } else if maxConsecutiveBad >= 2 || severeDigitCorruptCount >= 1 {
            ratio = min(ratio, 0.45)
        }
        return ratio
    }

    private static let legitimateDigitUnitSuffixes: Set<String> = [
        "st", "nd", "rd", "th", "er", "re", "e",
        "m", "km", "cm", "mm", "g", "kg", "s", "ms", "x", "px",
        "fps", "hz", "kb", "mb", "gb", "pt", "pts", "hp", "mp", "sp", "xp", "lv",
    ]

    /// Detects lowercase-letter + digit OCR corruption (e.g. `y00`, `g0`, `t0`, `0ne`, `1et`, `0f`)
    /// while preserving ALL-CAPS hardware/game codes (`PS2`, `3DS`, `N64`, `1UP`, `LV5`), ordinals
    /// (`1st`, `2nd`, `3rd`, `4th`), multipliers/versions (`x03`, `v2`, `Lv12`), and units (`60fps`, `100m`).
    public static func hasLowercaseDigitCorruption(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
        guard trimmed.count >= 2 else { return false }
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
        return true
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

    /// Detects anomalous internal case transitions typical of retro OCR corruption (`StarART`, `nEt`,
    /// `ButtOn`, `aBcD`) while allowing legitimate proper names (`iPhone`, `iOS`, `McDonald`, `ActRaiser`).
    public static func hasSuspiciousInternalCasing(_ token: String) -> Bool {
        let letters = token.filter { $0.isLetter && $0.isASCII }
        guard letters.count >= 3 else { return false }
        let chars = Array(letters)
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
        sessionDominantLanguage: String?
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
            // Once the game's dominant source language is firmly confirmed in this session (e.g. "en"),
            // focus Vision on that language first without multi-script wildcard overhead (slashing OCR latency
            // and preventing cross-script hallucinations on retro pixel fonts).
            if let sessionLang = sessionDominantLanguage,
               sessionLang != targetLanguage,
               !Self.nonLatinGameCodes.contains(sessionLang)
            {
                let focused = resolveVisionLocales(for: sessionLang)
                if !focused.isEmpty {
                    request.recognitionLanguages = focused
                    request.automaticallyDetectsLanguage = false
                    return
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

        let hasCompetingInstalledForeign = hypotheses.contains {
            installedSourceLanguages.contains($0.code)
                && $0.code != targetNorm
                && $0.prob >= 0.06
                && (latinCount == 0 || !Self.nonLatinGameCodes.contains($0.code))
        }

        // Only declare the screen "already in target language" when there is genuine multi-word
        // prose evidence (>= 4 words, >= 20 chars, >= 0.93 confidence, zero competing foreign hypothesis).
        // Short cognate menus like "Beginner Normal Expert" or "Continue Options" MUST NEVER abort translation!
        let strongTargetEvidence = words.count >= 4
            && combined.count >= 20
            && !hasCompetingInstalledForeign
            && (hypotheses.first.map { $0.code == targetNorm && $0.prob >= 0.93 } ?? false)

        if strongTargetEvidence, let targetNorm {
            // Even when strong target evidence exists, if the session already established a foreign
            // Latin language (e.g. an English game), require >= 0.97 confidence to flip to targetLang.
            if let sessionLang = sessionDominantLanguage, sessionLang != targetNorm {
                if let top = hypotheses.first, top.prob >= 0.97 && words.count >= 6 {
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
