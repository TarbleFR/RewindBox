import CoreGraphics
import Foundation

/// Presentation mode of translated game text on screen.
public enum RBTranslationDisplayStyle: String, Codable, Sendable, CaseIterable {
    /// Translated text is rendered directly over each detected game text block.
    case overlay
    /// Translated text is gathered into a clean subtitle bar at the bottom of the active screen.
    case subtitles
}

/// Availability status of an on-device Apple Translation language pair.
public enum RBTranslationAvailabilityState: String, Sendable, Equatable {
    case installed
    case supported
    case unsupported
    case unknown
}

/// Automatic background visual rendering profile inferred from the native game framebuffer
/// resolution before scaling so retro 2D pixel-art games (e.g. NES/SNES/GBA/MD/DS) and
/// 3D / textured-UI games (e.g. N64/PS1/GC/Wii/PS2/PSP/3DS/Switch/PS3) each receive tailored
/// OCR tolerances without manual configuration or per-game hardcoding.
public enum RBTranslationVisualProfile: String, Sendable, Equatable, Codable {
    /// Classic low-resolution 2D pixel-art framebuffers (e.g. GB/GBC/GBA, NES 256×240,
    /// SNES 256×224 & 512×224, Mega Drive / Neo Geo 320×224, DS 256×192 / 256×384).
    case retroPixel2D
    /// 3D polygonal / textured-UI or higher-resolution framebuffers (N64/PS1 320×240+,
    /// 3DS, PSP, GameCube, Wii, PS2, Switch, PS3, Xbox 360).
    case textured3D

    /// Automatically infers the rendering profile from the native pre-scale framebuffer dimensions.
    public static func infer(nativeWidth: Int, nativeHeight: Int) -> RBTranslationVisualProfile {
        guard nativeWidth > 0, nativeHeight > 0 else { return .textured3D }
        // Classic 2D pixel-art consoles (excluding 320×240 shared with N64/PS1 3D):
        if nativeWidth <= 320 && nativeHeight <= 240 && !(nativeWidth == 320 && nativeHeight == 240) {
            return .retroPixel2D
        }
        // SNES Hi-Res / PC Engine 512×224..240 2D modes:
        if nativeWidth == 512 && nativeHeight <= 240 {
            return .retroPixel2D
        }
        // Nintendo DS stacked dual-screen native framebuffer (256×384):
        if nativeWidth <= 256 && nativeHeight <= 384 {
            return .retroPixel2D
        }
        return .textured3D
    }
}

/// Persistent settings (global defaults or per-game override).
public struct RBTranslationSettings: Codable, Sendable, Equatable {
    public var enabled: Bool
    /// Source language BCP-47 identifier (e.g. "ja", "en", "zh-Hans", "ko") or "auto".
    public var sourceLanguage: String
    /// Target language BCP-47 identifier (default "fr" per RewindBox specification).
    public var targetLanguage: String
    /// When true, captures and translates automatically on an adaptive schedule.
    /// When false, translates only when triggered manually on demand.
    public var continuousMode: Bool
    public var displayStyle: RBTranslationDisplayStyle
    /// Backdrop opacity behind translated text (0.25 ... 1.0).
    public var backdropOpacity: Double
    /// Multiplier applied to auto-fitted font size (0.75 ... 1.50).
    public var textScale: Double
    /// Shows a discreet quick-translate pill on screen when enabled in manual mode.
    public var showQuickTranslateButton: Bool

    public static let defaultSettings = RBTranslationSettings(
        enabled: false,
        sourceLanguage: "auto",
        targetLanguage: "fr",
        continuousMode: true,
        displayStyle: .overlay,
        backdropOpacity: 0.88,
        textScale: 1.0,
        showQuickTranslateButton: true
    )

    public init(
        enabled: Bool = false,
        sourceLanguage: String = "auto",
        targetLanguage: String = "fr",
        continuousMode: Bool = true,
        displayStyle: RBTranslationDisplayStyle = .overlay,
        backdropOpacity: Double = 0.88,
        textScale: Double = 1.0,
        showQuickTranslateButton: Bool = true
    ) {
        self.enabled = enabled
        self.sourceLanguage = Self.normalizeLanguageCode(sourceLanguage, allowAuto: true)
        self.targetLanguage = Self.normalizeLanguageCode(targetLanguage, allowAuto: false)
        self.continuousMode = continuousMode
        self.displayStyle = displayStyle
        self.backdropOpacity = min(max(backdropOpacity, 0.25), 1.0)
        self.textScale = min(max(textScale, 0.75), 1.50)
        self.showQuickTranslateButton = showQuickTranslateButton
    }

    public func clamped() -> RBTranslationSettings {
        RBTranslationSettings(
            enabled: enabled,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            continuousMode: continuousMode,
            displayStyle: displayStyle,
            backdropOpacity: backdropOpacity,
            textScale: textScale,
            showQuickTranslateButton: showQuickTranslateButton
        )
    }

    public func toDictionary(isPerGameOverride: Bool) -> [String: Any] {
        [
            "enabled": enabled,
            "sourceLanguage": sourceLanguage,
            "targetLanguage": targetLanguage,
            "continuousMode": continuousMode,
            "displayStyle": displayStyle.rawValue,
            "backdropOpacity": backdropOpacity,
            "textScale": textScale,
            "showQuickTranslateButton": showQuickTranslateButton,
            "isPerGameOverride": isPerGameOverride,
        ]
    }

    public static func fromDictionary(_ dict: [String: Any]) -> RBTranslationSettings {
        let base = RBTranslationSettings.defaultSettings
        let enabled = (dict["enabled"] as? Bool) ?? base.enabled
        let source = (dict["sourceLanguage"] as? String) ?? base.sourceLanguage
        let target = (dict["targetLanguage"] as? String) ?? base.targetLanguage
        let continuous = (dict["continuousMode"] as? Bool) ?? base.continuousMode
        let styleRaw = (dict["displayStyle"] as? String) ?? base.displayStyle.rawValue
        let style = RBTranslationDisplayStyle(rawValue: styleRaw) ?? base.displayStyle
        let opacity = (dict["backdropOpacity"] as? NSNumber)?.doubleValue ?? base.backdropOpacity
        let scale = (dict["textScale"] as? NSNumber)?.doubleValue ?? base.textScale
        let quickButton = (dict["showQuickTranslateButton"] as? Bool) ?? base.showQuickTranslateButton
        return RBTranslationSettings(
            enabled: enabled,
            sourceLanguage: source,
            targetLanguage: target,
            continuousMode: continuous,
            displayStyle: style,
            backdropOpacity: opacity,
            textScale: scale,
            showQuickTranslateButton: quickButton
        )
    }

    public static func normalizeLanguageCode(_ raw: String, allowAuto: Bool) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return allowAuto ? "auto" : "fr"
        }
        let lower = trimmed.lowercased().replacingOccurrences(of: "_", with: "-")
        if lower == "auto" {
            return allowAuto ? "auto" : "fr"
        }
        if lower == "zh-hant" || lower == "zh-tw" || lower == "zh-hk" || lower == "zh-mo" {
            return "zh-Hant"
        }
        if lower == "zh" || lower == "zh-hans" || lower == "zh-cn" || lower == "zh-sg" {
            return "zh-Hans"
        }
        if lower == "pt-br" || lower == "pt" {
            return "pt"
        }
        if lower.contains("-") {
            let parts = lower.split(separator: "-")
            if parts.count == 2 {
                let lang = String(parts[0])
                let regionOrScript = String(parts[1])
                if regionOrScript.count == 4 {
                    return "\(lang)-\(regionOrScript.prefix(1).uppercased())\(regionOrScript.dropFirst())"
                }
                return "\(lang)-\(regionOrScript.uppercased())"
            }
        }
        return lower
    }
}

/// Normalized screen mapping for single-screen and multi-screen consoles (Nintendo DS / 3DS).
/// All rects use top-left origin normalized coordinates in [0, 1].
public struct RBTranslationScreenRegion: Sendable, Equatable {
    public let screenIndex: Int
    /// Crop rect inside the captured game texture / surface (top-left origin, 0..1).
    public let sourceRect: CGRect
    /// Output rect inside the host overlay view (top-left origin, 0..1).
    public let outputRect: CGRect
    /// Counter-clockwise 90-degree rotation steps (0, 1, 2, 3) applied to this screen.
    public let rotationSteps: Int

    public static let fullScreen = RBTranslationScreenRegion(
        screenIndex: 0,
        sourceRect: CGRect(x: 0, y: 0, width: 1, height: 1),
        outputRect: CGRect(x: 0, y: 0, width: 1, height: 1),
        rotationSteps: 0
    )

    public init(
        screenIndex: Int,
        sourceRect: CGRect,
        outputRect: CGRect,
        rotationSteps: Int = 0
    ) {
        self.screenIndex = screenIndex
        self.sourceRect = Self.clampNormalized(sourceRect)
        self.outputRect = Self.clampNormalized(outputRect)
        self.rotationSteps = ((rotationSteps % 4) + 4) % 4
    }

    private static func clampNormalized(_ rect: CGRect) -> CGRect {
        guard rect.width > 0.001, rect.height > 0.001,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite
        else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let x = min(max(rect.origin.x, 0.0), 0.999)
        let y = min(max(rect.origin.y, 0.0), 0.999)
        let w = min(max(rect.size.width, 0.001), 1.0 - x)
        let h = min(max(rect.size.height, 0.001), 1.0 - y)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Inferred horizontal alignment of a game text block, preserved when rendering translated overlays.
public enum RBTranslationTextAlignment: String, Codable, Sendable, Equatable {
    case leading
    case center
    case trailing
}

/// A single logical translatable segment inside a structured block (e.g. a paragraph, speaker heading,
/// or bulleted line) that preserves exact leading markers (`▶ `, `• `, `1. `) and trailing line breaks
/// (`\n`, `\n\n`) across translation so Apple Translation only transforms textual content.
public struct RBStructuredTextSegment: Sendable, Equatable {
    public let leadingMarker: String
    public let text: String
    public let trailingSeparator: String
    /// Optional screen-local normalized box covering strictly this segment's lines (enables partial
    /// isolation when one sentence in a dialogue box is clean and another remains OCR-corrupted).
    public let screenNormalizedBox: CGRect?

    public init(
        leadingMarker: String = "",
        text: String,
        trailingSeparator: String = "",
        screenNormalizedBox: CGRect? = nil
    ) {
        self.leadingMarker = leadingMarker
        self.text = text
        self.trailingSeparator = trailingSeparator
        self.screenNormalizedBox = screenNormalizedBox
    }
}

/// Raw OCR line in top-left normalized coordinates relative to its screen region [0, 1].
public struct RBRecognizedLine: Sendable, Equatable {
    public let text: String
    public let confidence: Float
    /// Normalized box within the screen region (top-left origin, 0..1).
    public let screenNormalizedBox: CGRect
    public let screenIndex: Int
    /// Output rect of the screen inside the host overlay view (top-left origin, 0..1).
    public let screenOutputRect: CGRect
    /// Source rect of the screen inside the captured pixel buffer / image (top-left origin, 0..1).
    public let screenSourceRect: CGRect
    /// Local visual foreground contrast prominence in `[0, 1]` measured on the clean game frame
    /// (`1.0` when constructed synthetically). Helps separate bright foreground UI from dim background logos.
    public let foregroundProminence: Float
    /// Optional alternative Vision OCR hypotheses (top candidates beyond the primary choice)
    /// preserved for `@MainActor` `UITextChecker` disambiguation when the primary read has noise.
    public let alternativeTexts: [String]

    public init(
        text: String,
        confidence: Float,
        screenNormalizedBox: CGRect,
        screenIndex: Int,
        screenOutputRect: CGRect,
        screenSourceRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        foregroundProminence: Float = 1.0,
        alternativeTexts: [String] = []
    ) {
        self.text = text
        self.confidence = confidence
        self.screenNormalizedBox = screenNormalizedBox
        self.screenIndex = screenIndex
        self.screenOutputRect = screenOutputRect
        self.screenSourceRect = screenSourceRect
        self.foregroundProminence = min(max(foregroundProminence, 0.0), 1.0)
        self.alternativeTexts = alternativeTexts
    }
}

/// Coherent grouped dialogue, menu item, subtitle, or description block.
public struct RBGroupedTextBlock: Sendable, Equatable {
    public let id: String
    public let text: String
    public let averageConfidence: Float
    /// Normalized box within the screen region (top-left origin, 0..1).
    public let screenNormalizedBox: CGRect
    /// Normalized box within the full overlay container (top-left origin, 0..1).
    public let overlayNormalizedBox: CGRect
    /// Normalized box within the captured source pixel buffer (top-left origin, 0..1) for exact ROI change locking.
    public let sourceNormalizedBox: CGRect
    public let screenIndex: Int
    public let screenOutputRect: CGRect
    public let lineCount: Int
    public let segments: [RBStructuredTextSegment]
    public let textAlignment: RBTranslationTextAlignment
    /// Combined OCR quality & orthographic cleanliness score in `[0.0, 1.0]`.
    public let qualityScore: Double
    /// Shared identifier linking aligned sibling items of the same vertical/horizontal menu list.
    public let menuGroupID: String?

    public init(
        id: String,
        text: String,
        averageConfidence: Float,
        screenNormalizedBox: CGRect,
        overlayNormalizedBox: CGRect,
        screenIndex: Int,
        screenOutputRect: CGRect,
        lineCount: Int,
        sourceNormalizedBox: CGRect? = nil,
        segments: [RBStructuredTextSegment]? = nil,
        textAlignment: RBTranslationTextAlignment = .leading,
        qualityScore: Double? = nil,
        menuGroupID: String? = nil
    ) {
        self.id = id
        self.text = text
        self.averageConfidence = averageConfidence
        self.screenNormalizedBox = screenNormalizedBox
        self.overlayNormalizedBox = overlayNormalizedBox
        self.sourceNormalizedBox = sourceNormalizedBox ?? overlayNormalizedBox
        self.screenIndex = screenIndex
        self.screenOutputRect = screenOutputRect
        self.lineCount = lineCount
        if let segments, !segments.isEmpty {
            self.segments = segments
        } else {
            self.segments = [RBStructuredTextSegment(text: text)]
        }
        self.textAlignment = textAlignment
        self.qualityScore = min(max(qualityScore ?? Double(averageConfidence), 0.0), 1.0)
        self.menuGroupID = menuGroupID
    }
}

/// Translated block ready for temporal stabilization and overlay rendering.
public struct RBTranslatedTextBlock: Sendable, Equatable {
    public let stableID: String
    public let sourceText: String
    public let translatedText: String
    public let targetLanguage: String
    public let isRightToLeft: Bool
    /// Normalized box within the overlay container (top-left origin, 0..1).
    public let overlayNormalizedBox: CGRect
    /// Normalized box within the captured source pixel buffer (top-left origin, 0..1) for exact ROI change locking.
    public let sourceNormalizedBox: CGRect
    public let screenIndex: Int
    /// Normalized rect of the game screen inside the overlay container (top-left origin, 0..1).
    public let screenOutputRect: CGRect
    public let lineCount: Int
    public let fromCache: Bool
    public let confidence: Float
    public let textAlignment: RBTranslationTextAlignment
    /// Combined OCR quality & orthographic cleanliness score in `[0.0, 1.0]`.
    public let qualityScore: Double
    /// Shared identifier linking aligned sibling items of the same vertical/horizontal menu list.
    public let menuGroupID: String?

    public init(
        stableID: String,
        sourceText: String,
        translatedText: String,
        targetLanguage: String,
        isRightToLeft: Bool,
        overlayNormalizedBox: CGRect,
        screenIndex: Int,
        screenOutputRect: CGRect,
        lineCount: Int,
        fromCache: Bool,
        confidence: Float = 1.0,
        sourceNormalizedBox: CGRect? = nil,
        textAlignment: RBTranslationTextAlignment = .leading,
        qualityScore: Double? = nil,
        menuGroupID: String? = nil
    ) {
        self.stableID = stableID
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.targetLanguage = targetLanguage
        self.isRightToLeft = isRightToLeft
        self.overlayNormalizedBox = overlayNormalizedBox
        self.sourceNormalizedBox = sourceNormalizedBox ?? overlayNormalizedBox
        self.screenIndex = screenIndex
        self.screenOutputRect = screenOutputRect
        self.lineCount = lineCount
        self.fromCache = fromCache
        self.confidence = confidence
        self.textAlignment = textAlignment
        self.qualityScore = min(max(qualityScore ?? Double(confidence), 0.0), 1.0)
        self.menuGroupID = menuGroupID
    }
}

/// Numeric-only runtime metrics snapshot (zero dialogue or screenshot content).
public struct RBTranslationMetricsSnapshot: Sendable, Equatable {
    public let engineId: String
    public let enabled: Bool
    public let continuousMode: Bool
    public let cadenceIntervalMs: Int
    public let framesEvaluated: Int
    public let framesSkippedUnchanged: Int
    public let framesDroppedQueue: Int
    public let ocrPasses: Int
    public let ocrP50Ms: Double
    public let ocrP95Ms: Double
    public let translationBatches: Int
    public let translationP50Ms: Double
    public let translationP95Ms: Double
    public let endToEndP50Ms: Double
    public let endToEndP95Ms: Double
    public let cacheHits: Int
    public let cacheMisses: Int
    public let cacheHitRatePercent: Double
    public let thermalState: String
    public let residentMemoryMB: Double
    public let offlineReady: Bool
    public let regionsRejectedHUD: Int
    public let regionsRejectedLowQuality: Int
    public let regionsMerged: Int
    public let menuItemsSeparated: Int
    public let regionsLocked: Int
    public let localizedROIPasses: Int
    public let uncertainRetries: Int
    public let stableSourceTranslationChanges: Int

    public init(
        engineId: String,
        enabled: Bool,
        continuousMode: Bool,
        cadenceIntervalMs: Int,
        framesEvaluated: Int,
        framesSkippedUnchanged: Int,
        framesDroppedQueue: Int,
        ocrPasses: Int,
        ocrP50Ms: Double,
        ocrP95Ms: Double,
        translationBatches: Int,
        translationP50Ms: Double,
        translationP95Ms: Double,
        endToEndP50Ms: Double,
        endToEndP95Ms: Double,
        cacheHits: Int,
        cacheMisses: Int,
        cacheHitRatePercent: Double,
        thermalState: String,
        residentMemoryMB: Double,
        offlineReady: Bool,
        regionsRejectedHUD: Int = 0,
        regionsRejectedLowQuality: Int = 0,
        regionsMerged: Int = 0,
        menuItemsSeparated: Int = 0,
        regionsLocked: Int = 0,
        localizedROIPasses: Int = 0,
        uncertainRetries: Int = 0,
        stableSourceTranslationChanges: Int = 0
    ) {
        self.engineId = engineId
        self.enabled = enabled
        self.continuousMode = continuousMode
        self.cadenceIntervalMs = cadenceIntervalMs
        self.framesEvaluated = framesEvaluated
        self.framesSkippedUnchanged = framesSkippedUnchanged
        self.framesDroppedQueue = framesDroppedQueue
        self.ocrPasses = ocrPasses
        self.ocrP50Ms = ocrP50Ms
        self.ocrP95Ms = ocrP95Ms
        self.translationBatches = translationBatches
        self.translationP50Ms = translationP50Ms
        self.translationP95Ms = translationP95Ms
        self.endToEndP50Ms = endToEndP50Ms
        self.endToEndP95Ms = endToEndP95Ms
        self.cacheHits = cacheHits
        self.cacheMisses = cacheMisses
        self.cacheHitRatePercent = cacheHitRatePercent
        self.thermalState = thermalState
        self.residentMemoryMB = residentMemoryMB
        self.offlineReady = offlineReady
        self.regionsRejectedHUD = regionsRejectedHUD
        self.regionsRejectedLowQuality = regionsRejectedLowQuality
        self.regionsMerged = regionsMerged
        self.menuItemsSeparated = menuItemsSeparated
        self.regionsLocked = regionsLocked
        self.localizedROIPasses = localizedROIPasses
        self.uncertainRetries = uncertainRetries
        self.stableSourceTranslationChanges = stableSourceTranslationChanges
    }
}
