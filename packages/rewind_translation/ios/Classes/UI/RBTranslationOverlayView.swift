import UIKit

/// Dedicated non-interactive graphic overlay rendering real-time translated game text.
///
/// Design invariants:
/// - `isUserInteractionEnabled = false` and `hitTest(_:with:) == nil`: NEVER intercepts touch controls.
/// - Supports `.overlay` (in-place auto-fitted boxes over original game text, clamped to each screen rect
///   so multi-screen Nintendo DS / 3DS translations never bleed across screens) and `.subtitles` (clean
///   bottom bar anchored to the active screen with safe-area padding).
/// - Full RTL support (`ar`, `he`, `fa`, `ur`) and Reduce Motion compliance.
@MainActor
public final class RBTranslationOverlayView: UIView {
    private var blocks: [RBTranslatedTextBlock] = []
    private var settings: RBTranslationSettings = .defaultSettings
    private var bubbleViewsByID: [String: RBTranslationBubbleView] = [:]
    private let subtitleContainer = RBTranslationBubbleView()
    private let statusBannerView = RBTranslationStatusBannerView()
    private var statusBannerDismissWork: DispatchWorkItem?

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true
        accessibilityElementsHidden = true

        subtitleContainer.isHidden = true
        subtitleContainer.alpha = 0
        addSubview(subtitleContainer)

        statusBannerView.isHidden = true
        statusBannerView.alpha = 0
        addSubview(statusBannerView)
    }

    public override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    public override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        false
    }

    public func apply(settings: RBTranslationSettings) {
        self.settings = settings
        if !settings.enabled {
            clear()
            return
        }
        renderBlocks(animated: false)
    }

    public func update(blocks: [RBTranslatedTextBlock], settings: RBTranslationSettings) {
        let targetBlocks = settings.enabled ? blocks : []
        if self.settings == settings && self.blocks == targetBlocks {
            return
        }
        self.settings = settings
        self.blocks = targetBlocks
        renderBlocks(animated: !UIAccessibility.isReduceMotionEnabled)
    }

    public func clear() {
        blocks.removeAll()
        for (_, view) in bubbleViewsByID {
            view.removeFromSuperview()
        }
        bubbleViewsByID.removeAll()
        subtitleContainer.isHidden = true
        subtitleContainer.alpha = 0
        hideStatusBanner(animated: false)
    }

    /// Displays a discreet non-interactive status pill near the top safe area (e.g. scanning,
    /// no text detected, or missing offline model) that never intercepts touches and auto-dismisses.
    public func showStatusBanner(_ message: String, duration: TimeInterval = 3.0) {
        statusBannerDismissWork?.cancel()
        statusBannerDismissWork = nil

        statusBannerView.configure(text: message)
        statusBannerView.isHidden = false
        bringSubviewToFront(statusBannerView)
        layoutStatusBanner()

        let animated = !UIAccessibility.isReduceMotionEnabled
        if animated && statusBannerView.alpha < 0.99 {
            UIView.animate(withDuration: 0.16) {
                self.statusBannerView.alpha = 1
            }
        } else {
            statusBannerView.alpha = 1
        }

        if duration > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.hideStatusBanner(animated: !UIAccessibility.isReduceMotionEnabled)
            }
            statusBannerDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        }
    }

    public func hideStatusBanner(animated: Bool = true) {
        statusBannerDismissWork?.cancel()
        statusBannerDismissWork = nil
        guard !statusBannerView.isHidden else { return }
        if animated {
            UIView.animate(withDuration: 0.18, animations: {
                self.statusBannerView.alpha = 0
            }, completion: { _ in
                if self.statusBannerView.alpha <= 0.01 {
                    self.statusBannerView.isHidden = true
                }
            })
        } else {
            statusBannerView.alpha = 0
            statusBannerView.isHidden = true
        }
    }

    /// Visible status banner text (also used by XCTests).
    public var currentStatusBannerText: String? {
        statusBannerView.isHidden ? nil : statusBannerView.currentText
    }

    /// True while at least one translated overlay/subtitle block is currently active.
    public var hasActiveBlocks: Bool {
        !blocks.isEmpty
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if !blocks.isEmpty {
            layoutRenderedViews()
        }
        if !statusBannerView.isHidden {
            layoutStatusBanner()
        }
    }

    private func layoutStatusBanner() {
        guard bounds.width > 40, bounds.height > 40 else { return }
        let horizontalMargin = max(16.0, safeAreaInsets.left, safeAreaInsets.right)
        let maxWidth = max(120.0, min(420.0, bounds.width - horizontalMargin * 2.0))
        let fitted = statusBannerView.fittingSize(forMaxWidth: maxWidth)
        let x = bounds.midX - fitted.width * 0.5
        let y = max(safeAreaInsets.top + 10.0, 12.0)
        statusBannerView.frame = CGRect(
            x: min(max(x, horizontalMargin), max(horizontalMargin, bounds.maxX - horizontalMargin - fitted.width)),
            y: y,
            width: fitted.width,
            height: fitted.height
        ).integral
    }

    /// Pure geometry helper computing the pixel frame for a translated overlay block inside `containerBounds`,
    /// clamped within its `screenOutputRect` so DS/3DS top & bottom screens stay cleanly isolated.
    public nonisolated static func computeOverlayFrame(
        for block: RBTranslatedTextBlock,
        in containerBounds: CGRect
    ) -> CGRect {
        guard containerBounds.width > 1, containerBounds.height > 1 else { return .zero }

        let screenRect = CGRect(
            x: containerBounds.minX + block.screenOutputRect.origin.x * containerBounds.width,
            y: containerBounds.minY + block.screenOutputRect.origin.y * containerBounds.height,
            width: max(1, block.screenOutputRect.width * containerBounds.width),
            height: max(1, block.screenOutputRect.height * containerBounds.height)
        )

        var raw = CGRect(
            x: containerBounds.minX + block.overlayNormalizedBox.origin.x * containerBounds.width,
            y: containerBounds.minY + block.overlayNormalizedBox.origin.y * containerBounds.height,
            width: block.overlayNormalizedBox.width * containerBounds.width,
            height: block.overlayNormalizedBox.height * containerBounds.height
        )

        // Add backdrop padding tailored to element kind:
        // - Wide multi-line dialogue boxes get generous breathing room so longer French/European
        //   translations fill the dialogue box comfortably at readable font sizes.
        // - Single-line discrete menu items stay compact horizontally so adjacent selection cursors
        //   (`▶`, icons) remain clearly visible beside the option.
        let isDialogueBox = block.lineCount >= 2 && block.overlayNormalizedBox.width >= 0.36
        let isMenuOption = block.menuGroupID != nil && block.lineCount <= 1
        let isSingleLineDialogue = !isMenuOption && block.lineCount <= 1 && block.overlayNormalizedBox.width >= 0.22
        let isWideSingleLineButton = !isMenuOption && block.lineCount <= 1 && block.overlayNormalizedBox.width >= 0.14
        let padX: CGFloat
        let padY: CGFloat
        if isDialogueBox {
            padX = max(7.0, min(14.0, screenRect.width * 0.022))
            padY = max(5.0, min(11.0, raw.height * 0.16))
        } else if isMenuOption {
            padX = max(3.5, min(7.0, raw.height * 0.16))
            padY = max(2.0, min(5.0, raw.height * 0.11))
        } else if isSingleLineDialogue {
            padX = max(7.0, min(13.0, raw.height * 0.26))
            padY = max(5.0, min(9.0, raw.height * 0.22))
        } else if isWideSingleLineButton {
            padX = max(6.0, min(12.0, raw.height * 0.24))
            padY = max(3.5, min(7.0, raw.height * 0.16))
        } else {
            padX = max(6.0, min(12.0, raw.height * 0.28))
            padY = max(3.5, min(7.0, raw.height * 0.16))
        }
        raw = raw.insetBy(dx: -padX, dy: -padY)

        // Guarantee a readable minimum width/height for short translated words and 1-line dialogues.
        var minWidth = min(screenRect.width - 8.0, max(44.0, raw.width))
        if block.lineCount <= 1, raw.width < 92.0, block.translatedText.count > block.sourceText.count + 1 {
            minWidth = min(screenRect.width - 8.0, max(minWidth, min(raw.width * 1.28, raw.width + 22.0)))
        }
        let minHeightFloor: CGFloat = isSingleLineDialogue ? 30.0 : 24.0
        let minHeight = min(screenRect.height - 8.0, max(minHeightFloor, raw.height))
        raw.size.width = min(max(raw.width, minWidth), max(1, screenRect.width - 6.0))
        raw.size.height = min(max(raw.height, minHeight), max(1, screenRect.height - 6.0))

        // Clamp strictly inside the originating screen rect (critical for DS/3DS dual screens).
        let insetScreen = screenRect.insetBy(dx: 3.0, dy: 3.0)
        if insetScreen.width > 0 && insetScreen.height > 0 {
            raw.origin.x = min(max(raw.origin.x, insetScreen.minX), max(insetScreen.minX, insetScreen.maxX - raw.width))
            raw.origin.y = min(max(raw.origin.y, insetScreen.minY), max(insetScreen.minY, insetScreen.maxY - raw.height))
        }
        return raw.integral
    }

    /// Computes overlay frames for all active blocks while trimming excessive inter-item padding so
    /// distinct stacked menu entries (e.g. `Beginner` / `Normal` / `Expert`) or side-by-side columns
    /// remain crisply separated and never bleed into one another.
    public nonisolated static func computeOverlayFrames(
        for blocks: [RBTranslatedTextBlock],
        in containerBounds: CGRect
    ) -> [CGRect] {
        guard !blocks.isEmpty else { return [] }
        var frames = blocks.map { computeOverlayFrame(for: $0, in: containerBounds) }
        guard blocks.count > 1, containerBounds.width > 1, containerBounds.height > 1 else {
            return frames
        }

        let rawRects = blocks.map { block in
            CGRect(
                x: containerBounds.minX + block.overlayNormalizedBox.origin.x * containerBounds.width,
                y: containerBounds.minY + block.overlayNormalizedBox.origin.y * containerBounds.height,
                width: block.overlayNormalizedBox.width * containerBounds.width,
                height: block.overlayNormalizedBox.height * containerBounds.height
            )
        }
        let minGap: CGFloat = 2.0

        for i in 0..<(blocks.count - 1) {
            for j in (i + 1)..<blocks.count {
                guard blocks[i].screenIndex == blocks[j].screenIndex else { continue }

                // 1. Resolve padding overlap between vertically separated distinct items (stacked menus/rows).
                let overlapX = min(frames[i].maxX, frames[j].maxX) - max(frames[i].minX, frames[j].minX)
                if overlapX > 2.0 {
                    let topIdx: Int
                    let bottomIdx: Int
                    if rawRects[i].midY <= rawRects[j].midY {
                        topIdx = i
                        bottomIdx = j
                    } else {
                        topIdx = j
                        bottomIdx = i
                    }
                    let topRaw = rawRects[topIdx]
                    let bottomRaw = rawRects[bottomIdx]
                    if topRaw.maxY <= bottomRaw.minY + 3.0,
                       frames[topIdx].maxY + minGap > frames[bottomIdx].minY
                    {
                        let midY = floor((topRaw.maxY + bottomRaw.minY) * 0.5)
                        let newTopMaxY = max(frames[topIdx].minY + 14.0, midY - minGap * 0.5)
                        let newBottomMinY = min(frames[bottomIdx].maxY - 14.0, midY + minGap * 0.5)
                        if newTopMaxY < frames[topIdx].maxY {
                            frames[topIdx].size.height = max(14.0, newTopMaxY - frames[topIdx].minY)
                        }
                        if newBottomMinY > frames[bottomIdx].minY {
                            let bottomMaxY = frames[bottomIdx].maxY
                            frames[bottomIdx].origin.y = newBottomMinY
                            frames[bottomIdx].size.height = max(14.0, bottomMaxY - newBottomMinY)
                        }
                        continue
                    }
                }

                // 2. Resolve padding overlap between horizontally separated columns (two-column RPG menus/tables).
                let overlapY = min(frames[i].maxY, frames[j].maxY) - max(frames[i].minY, frames[j].minY)
                if overlapY > 2.0 {
                    let leftIdx: Int
                    let rightIdx: Int
                    if rawRects[i].midX <= rawRects[j].midX {
                        leftIdx = i
                        rightIdx = j
                    } else {
                        leftIdx = j
                        rightIdx = i
                    }
                    let leftRaw = rawRects[leftIdx]
                    let rightRaw = rawRects[rightIdx]
                    if leftRaw.maxX <= rightRaw.minX + 3.0,
                       frames[leftIdx].maxX + minGap > frames[rightIdx].minX
                    {
                        let midX = floor((leftRaw.maxX + rightRaw.minX) * 0.5)
                        let newLeftMaxX = max(frames[leftIdx].minX + 24.0, midX - minGap * 0.5)
                        let newRightMinX = min(frames[rightIdx].maxX - 24.0, midX + minGap * 0.5)
                        if newLeftMaxX < frames[leftIdx].maxX {
                            frames[leftIdx].size.width = max(24.0, newLeftMaxX - frames[leftIdx].minX)
                        }
                        if newRightMinX > frames[rightIdx].minX {
                            let rightMaxX = frames[rightIdx].maxX
                            frames[rightIdx].origin.x = newRightMinX
                            frames[rightIdx].size.width = max(24.0, rightMaxX - newRightMinX)
                        }
                    }
                }
            }
        }

        return frames.map(\.integral)
    }

    private func renderBlocks(animated: Bool) {
        guard settings.enabled, !blocks.isEmpty else {
            hideAll(animated: animated)
            return
        }

        switch settings.displayStyle {
        case .overlay:
            subtitleContainer.isHidden = true
            subtitleContainer.alpha = 0

            let incomingIDs = Set(blocks.map(\.stableID))
            let incomingFrames = Self.computeOverlayFrames(for: blocks, in: bounds)
            for (id, existing) in bubbleViewsByID where !incomingIDs.contains(id) {
                bubbleViewsByID.removeValue(forKey: id)
                // Never cross-fade a departing bubble on top of an incoming bubble in the same area.
                let overlapsIncoming = incomingFrames.contains { frame in
                    RBTranslationStabilizer.overlapRatio(existing.frame, frame) >= 0.15
                }
                if animated && !overlapsIncoming {
                    UIView.animate(withDuration: 0.14, animations: {
                        existing.alpha = 0
                    }, completion: { _ in
                        existing.removeFromSuperview()
                    })
                } else {
                    existing.removeFromSuperview()
                }
            }

            var activeBubbles: [(block: RBTranslatedTextBlock, bubble: RBTranslationBubbleView)] = []
            activeBubbles.reserveCapacity(blocks.count)

            for (index, block) in blocks.enumerated() {
                let bubble: RBTranslationBubbleView
                let isNew: Bool
                if let existing = bubbleViewsByID[block.stableID] {
                    bubble = existing
                    isNew = false
                } else {
                    bubble = RBTranslationBubbleView()
                    bubble.alpha = animated ? 0 : 1
                    addSubview(bubble)
                    bubbleViewsByID[block.stableID] = bubble
                    isNew = true
                }

                let frame = incomingFrames[index]
                bubble.frame = frame
                bubble.configure(
                    text: block.translatedText,
                    isRightToLeft: block.isRightToLeft,
                    textAlignment: block.textAlignment,
                    backdropOpacity: settings.backdropOpacity,
                    textScale: settings.textScale,
                    lineCountHint: block.lineCount,
                    isSubtitleBar: false,
                    maxFontSizeOverride: nil
                )
                activeBubbles.append((block, bubble))

                if isNew && animated {
                    UIView.animate(withDuration: 0.16) {
                        bubble.alpha = 1
                    }
                } else {
                    bubble.alpha = 1
                }
            }
            harmonizeMenuGroupFonts(activeBubbles)

        case .subtitles:
            for (_, view) in bubbleViewsByID {
                view.removeFromSuperview()
            }
            bubbleViewsByID.removeAll()

            let combinedText = blocks.map(\.translatedText).joined(separator: "\n")
            let isRTL = blocks.first?.isRightToLeft ?? false
            subtitleContainer.isHidden = false
            subtitleContainer.configure(
                text: combinedText,
                isRightToLeft: isRTL,
                textAlignment: .center,
                backdropOpacity: max(settings.backdropOpacity, 0.72),
                textScale: settings.textScale,
                lineCountHint: max(1, combinedText.components(separatedBy: "\n").count),
                isSubtitleBar: true
            )
            layoutSubtitleContainer()
            if animated && subtitleContainer.alpha < 0.99 {
                UIView.animate(withDuration: 0.16) {
                    self.subtitleContainer.alpha = 1
                }
            } else {
                subtitleContainer.alpha = 1
            }
        }
    }

    private func layoutRenderedViews() {
        switch settings.displayStyle {
        case .overlay:
            let frames = Self.computeOverlayFrames(for: blocks, in: bounds)
            var activeBubbles: [(block: RBTranslatedTextBlock, bubble: RBTranslationBubbleView)] = []
            for (index, block) in blocks.enumerated() {
                guard let bubble = bubbleViewsByID[block.stableID] else { continue }
                bubble.frame = frames[index]
                bubble.refitFont(maxFontSizeOverride: nil)
                activeBubbles.append((block, bubble))
            }
            harmonizeMenuGroupFonts(activeBubbles)
        case .subtitles:
            layoutSubtitleContainer()
        }
    }

    /// Harmonizes font size across sibling items of the same menu group (`Mode histoire` / `Continuer` /
    /// `Mode action`, `Débutant` / `Normal` / `Expert`, `Oui` / `Non`) so aligned choices share consistent typography.
    private func harmonizeMenuGroupFonts(
        _ entries: [(block: RBTranslatedTextBlock, bubble: RBTranslationBubbleView)]
    ) {
        var groups: [String: [RBTranslationBubbleView]] = [:]
        for entry in entries {
            guard let groupID = entry.block.menuGroupID else { continue }
            groups[groupID, default: []].append(entry.bubble)
        }
        for (_, groupBubbles) in groups where groupBubbles.count >= 2 {
            let minFitted = groupBubbles.map(\.fittedFontSize).min() ?? 0
            guard minFitted >= 10.0 else { continue }
            for bubble in groupBubbles where bubble.fittedFontSize > minFitted + 0.5 {
                bubble.refitFont(maxFontSizeOverride: minFitted)
            }
        }
    }

    private func layoutSubtitleContainer() {
        guard bounds.width > 20, bounds.height > 20 else { return }
        // Anchor subtitle bar inside the lowest active screen (or full screen) with safe-area respect.
        let primaryScreen = blocks
            .map(\.screenOutputRect)
            .max(by: { $0.maxY < $1.maxY }) ?? CGRect(x: 0, y: 0, width: 1, height: 1)

        let screenRect = CGRect(
            x: bounds.minX + primaryScreen.origin.x * bounds.width,
            y: bounds.minY + primaryScreen.origin.y * bounds.height,
            width: primaryScreen.width * bounds.width,
            height: primaryScreen.height * bounds.height
        )
        let horizontalMargin = max(14.0, safeAreaInsets.left, safeAreaInsets.right)
        let maxWidth = max(120.0, min(screenRect.width - 24.0, bounds.width - horizontalMargin * 2.0))
        let maxHeight = min(screenRect.height * 0.36, 150.0)
        let fitted = subtitleContainer.fittingSize(forMaxWidth: maxWidth, maxHeight: maxHeight)

        let bottomPadding = max(12.0, safeAreaInsets.bottom + 8.0)
        let maxBottom = min(bounds.maxY - bottomPadding, screenRect.maxY - 10.0)
        let originX = screenRect.midX - fitted.width * 0.5
        let clampedX = min(max(originX, horizontalMargin), max(horizontalMargin, bounds.maxX - horizontalMargin - fitted.width))
        let originY = max(safeAreaInsets.top + 8.0, maxBottom - fitted.height)

        subtitleContainer.frame = CGRect(
            x: clampedX,
            y: originY,
            width: fitted.width,
            height: fitted.height
        ).integral
    }

    private func hideAll(animated: Bool) {
        // Snapshot and detach tracked references immediately so a new `update(blocks:)` arriving
        // mid-fade can NEVER have its fresh bubbles wiped out by the stale fade-out completion.
        let departing = Array(bubbleViewsByID.values)
        bubbleViewsByID.removeAll()
        let work = {
            for view in departing {
                view.alpha = 0
            }
            self.subtitleContainer.alpha = 0
        }
        let cleanup = {
            for view in departing {
                view.removeFromSuperview()
            }
            if self.blocks.isEmpty {
                self.subtitleContainer.isHidden = true
            }
        }
        if animated {
            UIView.animate(withDuration: 0.14, animations: work) { _ in cleanup() }
        } else {
            work()
            cleanup()
        }
    }
}

/// Individual contrast-safe bubble rendering auto-fitted translated text with full RTL & wrapping support.
@MainActor
private final class RBTranslationBubbleView: UIView {
    private let label = UILabel()
    private var currentText: String = ""
    private var currentIsRTL: Bool = false
    private var currentTextAlignment: RBTranslationTextAlignment = .leading
    private var currentBackdropOpacity: Double = -1.0
    private var currentTextScale: Double = 1.0
    private var currentLineCountHint: Int = 1
    private var currentIsSubtitleBar: Bool = false
    private var currentMaxFontSizeOverride: CGFloat?
    private var lastFittedBoundsSize: CGSize = .zero
    private(set) var fittedFontSize: CGFloat = 13.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.5
        layer.borderColor = UIColor(white: 1.0, alpha: 0.16).cgColor
        clipsToBounds = true

        label.numberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.textColor = .white
        label.shadowColor = UIColor(white: 0.0, alpha: 0.70)
        label.shadowOffset = CGSize(width: 0, height: 1)
        label.adjustsFontSizeToFitWidth = false
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    func configure(
        text: String,
        isRightToLeft: Bool,
        textAlignment: RBTranslationTextAlignment = .leading,
        backdropOpacity: Double,
        textScale: Double,
        lineCountHint: Int,
        isSubtitleBar: Bool,
        maxFontSizeOverride: CGFloat? = nil
    ) {
        let clampedHint = max(1, lineCountHint)
        if currentText == text,
           currentIsRTL == isRightToLeft,
           currentTextAlignment == textAlignment,
           abs(currentBackdropOpacity - backdropOpacity) < 0.001,
           abs(currentTextScale - textScale) < 0.001,
           currentLineCountHint == clampedHint,
           currentIsSubtitleBar == isSubtitleBar,
           currentMaxFontSizeOverride == maxFontSizeOverride,
           lastFittedBoundsSize == bounds.size
        {
            return
        }

        currentText = text
        currentIsRTL = isRightToLeft
        currentTextAlignment = textAlignment
        currentBackdropOpacity = backdropOpacity
        currentTextScale = textScale
        currentLineCountHint = clampedHint
        currentIsSubtitleBar = isSubtitleBar
        currentMaxFontSizeOverride = maxFontSizeOverride

        let baseAlpha = CGFloat(min(max(backdropOpacity, 0.25), 1.0))
        // Overlay cards sit directly on top of high-contrast bright white game text; render fully
        // opaque when the user selects standard/opaque masking (>= 0.75) so zero underlying bright
        // retro pixels bleed through on OLED displays, while preserving explicit translucency (< 0.55).
        let alpha: CGFloat
        if !isSubtitleBar && baseAlpha >= 0.75 {
            alpha = 1.0
        } else if !isSubtitleBar && baseAlpha >= 0.55 {
            alpha = min(1.0, baseAlpha + (1.0 - baseAlpha) * 0.90)
        } else {
            alpha = baseAlpha
        }
        backgroundColor = UIColor(red: 0.04, green: 0.04, blue: 0.07, alpha: alpha)
        layer.cornerRadius = isSubtitleBar ? 12.0 : 7.0

        semanticContentAttribute = isRightToLeft ? .forceRightToLeft : .forceLeftToRight
        label.semanticContentAttribute = semanticContentAttribute

        refitFont(maxFontSizeOverride: maxFontSizeOverride)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let insetX: CGFloat = currentIsSubtitleBar ? 14.0 : 7.0
        let insetY: CGFloat = currentIsSubtitleBar ? 8.0 : 3.0
        label.frame = bounds.insetBy(dx: insetX, dy: insetY)
    }

    func refitFont(maxFontSizeOverride: CGFloat? = nil) {
        currentMaxFontSizeOverride = maxFontSizeOverride
        let insetX: CGFloat = currentIsSubtitleBar ? 14.0 : 7.0
        let insetY: CGFloat = currentIsSubtitleBar ? 8.0 : 3.0
        let availableWidth = max(24.0, bounds.width - insetX * 2.0)
        let availableHeight = max(14.0, bounds.height - insetY * 2.0)

        let explicitLineCount = max(1, currentText.components(separatedBy: "\n").count)
        let effectiveLineHint = max(currentLineCountHint, explicitLineCount)
        let hasExplicitLineBreaks = explicitLineCount > 1
        let preferSingleLine = (!currentIsSubtitleBar && currentLineCountHint == 1 && !hasExplicitLineBreaks)

        let baseSize: CGFloat
        if currentIsSubtitleBar {
            baseSize = 15.5 * CGFloat(currentTextScale)
        } else {
            let lineHeightBudget = availableHeight / CGFloat(effectiveLineHint)
            let headroomEstimated = min(
                max(availableHeight * (explicitLineCount == 1 ? 0.78 : 0.65), 14.0),
                23.0
            )
            let estimated = min(max(max(lineHeightBudget * 0.84, headroomEstimated), 12.5), 24.0)
            baseSize = estimated * CGFloat(currentTextScale)
        }

        let minSize: CGFloat = currentIsSubtitleBar ? 12.0 : (bounds.height < 22.0 ? 9.5 : 11.0)
        var maxSize: CGFloat = currentIsSubtitleBar ? 24.0 : 26.0
        if let maxFontSizeOverride {
            maxSize = min(maxSize, max(minSize, maxFontSizeOverride))
        }
        var chosenSize = min(max(baseSize, minSize), maxSize)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = currentIsSubtitleBar ? 2.5 : 1.5
        paragraph.paragraphSpacing = hasExplicitLineBreaks ? (currentIsSubtitleBar ? 4.0 : 3.5) : 0.0
        paragraph.baseWritingDirection = currentIsRTL ? .rightToLeft : .leftToRight
        if currentIsSubtitleBar {
            paragraph.alignment = .center
        } else {
            switch currentTextAlignment {
            case .center:
                paragraph.alignment = .center
            case .trailing:
                paragraph.alignment = currentIsRTL ? .left : .right
            case .leading:
                paragraph.alignment = currentIsRTL ? .right : .left
            }
        }

        // Step down cleanly (0.5pt increments) so translated paragraphs fill the box comfortably
        // without clipping or shrinking unnecessarily into tiny unreadable text.
        while chosenSize > minSize {
            let font = UIFont.systemFont(ofSize: chosenSize, weight: .semibold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .paragraphStyle: paragraph,
            ]
            let measured = (currentText as NSString).boundingRect(
                with: CGSize(width: availableWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: attrs,
                context: nil
            )
            let fitsHeight = measured.height <= availableHeight + 2.5
            let fitsSingleLine = !preferSingleLine || measured.height <= font.lineHeight * 1.40
            if fitsHeight && fitsSingleLine {
                break
            }
            chosenSize = max(minSize, chosenSize - 0.5)
        }

        fittedFontSize = max(minSize, chosenSize)
        let finalFont = UIFont.systemFont(ofSize: fittedFontSize, weight: .semibold)
        label.attributedText = NSAttributedString(
            string: currentText,
            attributes: [
                .font: finalFont,
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
            ]
        )
        lastFittedBoundsSize = bounds.size
        setNeedsLayout()
    }

    func fittingSize(forMaxWidth maxWidth: CGFloat, maxHeight: CGFloat) -> CGSize {
        let insetX: CGFloat = 14.0
        let insetY: CGFloat = 8.0
        let textWidth = max(60.0, maxWidth - insetX * 2.0)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2.5
        paragraph.baseWritingDirection = currentIsRTL ? .rightToLeft : .leftToRight
        paragraph.alignment = .center

        let minSize: CGFloat = 11.5
        var size = min(max(15.5 * CGFloat(currentTextScale), minSize), 24.0)
        var measured = CGRect.zero

        while size >= minSize {
            let font = UIFont.systemFont(ofSize: size, weight: .semibold)
            measured = (currentText as NSString).boundingRect(
                with: CGSize(width: textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font, .paragraphStyle: paragraph],
                context: nil
            )
            if measured.height + insetY * 2.0 <= maxHeight || size <= minSize {
                break
            }
            size -= 1.0
        }

        let finalFont = UIFont.systemFont(ofSize: max(minSize, size), weight: .semibold)
        label.attributedText = NSAttributedString(
            string: currentText,
            attributes: [
                .font: finalFont,
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
            ]
        )

        let outW = min(maxWidth, ceil(measured.width) + insetX * 2.0 + 4.0)
        let outH = min(maxHeight, ceil(measured.height) + insetY * 2.0 + 2.0)
        return CGSize(width: max(88.0, outW), height: max(34.0, outH))
    }
}

/// Optional discreet floating button shown ONLY in Manual On-Demand mode so the player can
/// translate the current dialogue with one tap without opening the full in-game menu.
@MainActor
public final class RBTranslationQuickTriggerButton: UIButton {
    private var tapHandler: (() -> Void)?

    public init(title: String, onTap: @escaping () -> Void) {
        self.tapHandler = onTap
        super.init(frame: .zero)
        var config = UIButton.Configuration.filled()
        config.title = title
        config.image = UIImage(systemName: "translate")
        config.imagePadding = 6
        config.cornerStyle = .capsule
        config.baseBackgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.15, alpha: 0.86)
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var copy = incoming
            copy.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
            return copy
        }
        configuration = config
        layer.borderWidth = 0.75
        layer.borderColor = UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 0.65).cgColor
        layer.cornerRadius = 17
        clipsToBounds = true
        addTarget(self, action: #selector(handleTap), for: .touchUpInside)
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateTitle(_ title: String) {
        var config = configuration ?? UIButton.Configuration.filled()
        config.title = title
        configuration = config
        sizeToFit()
    }

    @objc private func handleTap() {
        tapHandler?()
    }
}

/// Discreet non-interactive pill displayed briefly for manual translation status or missing offline packs.
@MainActor
private final class RBTranslationStatusBannerView: UIView {
    private let label = UILabel()
    private(set) var currentText: String = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor(red: 0.08, green: 0.08, blue: 0.12, alpha: 0.90)
        layer.cornerCurve = .continuous
        layer.cornerRadius = 15.0
        layer.borderWidth = 0.75
        layer.borderColor = UIColor(red: 0.49, green: 0.36, blue: 1.0, alpha: 0.55).cgColor
        clipsToBounds = true

        label.numberOfLines = 2
        label.textAlignment = .center
        label.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .white
        addSubview(label)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    func configure(text: String) {
        currentText = text
        label.text = text
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 14.0, dy: 6.0)
    }

    func fittingSize(forMaxWidth maxWidth: CGFloat) -> CGSize {
        let textWidth = max(60.0, maxWidth - 28.0)
        let measured = (currentText as NSString).boundingRect(
            with: CGSize(width: textWidth, height: 60.0),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: label.font as Any],
            context: nil
        )
        let w = min(maxWidth, ceil(measured.width) + 28.0)
        let h = max(30.0, ceil(measured.height) + 12.0)
        return CGSize(width: w, height: h)
    }
}
