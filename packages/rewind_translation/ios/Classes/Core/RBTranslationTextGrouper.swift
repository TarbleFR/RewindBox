import CoreGraphics
import Foundation

/// Groups raw Apple Vision OCR line observations into coherent sentences, dialogue boxes,
/// menus, descriptions, and subtitles while preserving multi-column layouts and multi-screen
/// coordinates (Nintendo DS / 3DS).
public enum RBTranslationTextGrouper {
    public struct Options: Sendable {
        public let minimumConfidence: Float
        public let maxVerticalGapFactor: CGFloat
        public let maxHeightRatio: CGFloat
        public let minHorizontalOverlapOrMargin: CGFloat
        public let maxBlocksPerScreen: Int

        public static let `default` = Options(
            minimumConfidence: 0.25,
            maxVerticalGapFactor: 1.40,
            maxHeightRatio: 1.85,
            minHorizontalOverlapOrMargin: 0.04,
            maxBlocksPerScreen: 14
        )

        public init(
            minimumConfidence: Float = 0.25,
            maxVerticalGapFactor: CGFloat = 1.40,
            maxHeightRatio: CGFloat = 1.85,
            minHorizontalOverlapOrMargin: CGFloat = 0.04,
            maxBlocksPerScreen: Int = 14
        ) {
            self.minimumConfidence = minimumConfidence
            self.maxVerticalGapFactor = maxVerticalGapFactor
            self.maxHeightRatio = maxHeightRatio
            self.minHorizontalOverlapOrMargin = minHorizontalOverlapOrMargin
            self.maxBlocksPerScreen = max(1, maxBlocksPerScreen)
        }
    }

    /// Converts an Apple Vision bottom-left normalized bounding box into a UIKit top-left normalized box.
    public static func visionToTopLeft(_ visionRect: CGRect) -> CGRect {
        let x = min(max(visionRect.origin.x, 0.0), 1.0)
        let y = min(max(1.0 - visionRect.origin.y - visionRect.size.height, 0.0), 1.0)
        let w = min(max(visionRect.size.width, 0.0), 1.0 - x)
        let h = min(max(visionRect.size.height, 0.0), 1.0 - y)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Maps a screen-local normalized box (top-left) into the full overlay container coordinates.
    public static func mapScreenBoxToOverlay(screenBox: CGRect, screenOutputRect: CGRect) -> CGRect {
        let x = screenOutputRect.origin.x + screenBox.origin.x * screenOutputRect.size.width
        let y = screenOutputRect.origin.y + screenBox.origin.y * screenOutputRect.size.height
        let w = screenBox.size.width * screenOutputRect.size.width
        let h = screenBox.size.height * screenOutputRect.size.height
        return CGRect(x: x, y: y, width: w, height: h)
    }

    /// Filters non-translatable noise (pure punctuation, lone digits/HUD counters, or a single
    /// hallucinated CJK glyph glued to score digits such as `"泰98869888"`).
    public static func isMeaningfulGameText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var letterCount = 0
        var cjkCount = 0
        var digitCount = 0
        for scalar in trimmed.unicodeScalars {
            if isCJKScalar(scalar) {
                cjkCount += 1
                letterCount += 1
            } else if CharacterSet.letters.contains(scalar) {
                letterCount += 1
            } else if CharacterSet.decimalDigits.contains(scalar) {
                digitCount += 1
            }
        }

        // Genuine CJK words/sentences (2+ CJK chars, or 1 standalone CJK word without a string of score digits).
        if cjkCount >= 2 { return true }
        if cjkCount == 1 {
            return digitCount <= 1
        }
        // Reject HUD score/HP counters where digits dominate a tiny 1-2 letter prefix (e.g. "SP 020/020").
        if digitCount >= 3 && letterCount <= 2 {
            return false
        }
        // For Latin/Cyrillic/etc., require at least 2 letters so isolated button icons ("A", "X", "99") aren't mangled.
        return letterCount >= 2
    }

    /// Returns true when the translated text is effectively unchanged from the original OCR text
    /// (ignoring case, whitespace, and leading/trailing punctuation), so identical proper names or
    /// HUD acronyms aren't covered by redundant dark boxes.
    public static func isEffectivelyUntranslated(source: String, translated: String) -> Bool {
        func canonical(_ s: String) -> String {
            let trimmed = RBTranslationCache.normalizeTextForKey(s)
                .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
            return trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        let a = canonical(source)
        let b = canonical(translated)
        guard !a.isEmpty, !b.isEmpty else { return true }
        return a == b
    }

    /// Groups recognized lines per screen into ordered `RBGroupedTextBlock`s.
    public static func group(lines: [RBRecognizedLine], options: Options = .default) -> [RBGroupedTextBlock] {
        let filtered = lines.filter { line in
            line.confidence >= options.minimumConfidence
                && line.screenNormalizedBox.width >= 0.010
                && line.screenNormalizedBox.height >= 0.008
                && isMeaningfulGameText(line.text)
        }
        guard !filtered.isEmpty else { return [] }

        let byScreen = Dictionary(grouping: filtered, by: \.screenIndex)
        var allBlocks: [RBGroupedTextBlock] = []

        for screenIndex in byScreen.keys.sorted() {
            guard let screenLines = byScreen[screenIndex], !screenLines.isEmpty else { continue }
            let screenOutputRect = screenLines[0].screenOutputRect

            // Step 1: sort top-to-bottom, then left-to-right within the same visual row.
            let sorted = screenLines.sorted { a, b in
                let rowTolerance = min(a.screenNormalizedBox.height, b.screenNormalizedBox.height) * 0.45
                if abs(a.screenNormalizedBox.midY - b.screenNormalizedBox.midY) <= rowTolerance {
                    return a.screenNormalizedBox.minX < b.screenNormalizedBox.minX
                }
                return a.screenNormalizedBox.minY < b.screenNormalizedBox.minY
            }

            // Step 2: merge fragments that sit on the same visual line with a tiny horizontal gap.
            var mergedHorizontal: [RBRecognizedLine] = []
            for line in sorted {
                if let last = mergedHorizontal.last, shouldJoinSameRow(last, line) {
                    let combinedText = joinFragments(last.text, line.text, sameLine: true)
                    let combinedBox = last.screenNormalizedBox.union(line.screenNormalizedBox)
                    let avgConf = (last.confidence + line.confidence) * 0.5
                    mergedHorizontal[mergedHorizontal.count - 1] = RBRecognizedLine(
                        text: combinedText,
                        confidence: avgConf,
                        screenNormalizedBox: combinedBox,
                        screenIndex: screenIndex,
                        screenOutputRect: screenOutputRect
                    )
                } else {
                    mergedHorizontal.append(line)
                }
            }

            // Step 3: cluster vertically adjacent lines into dialogue paragraphs / descriptions
            // without merging separate columns in RPG menus or distant HUD blocks.
            var clusters: [[RBRecognizedLine]] = []
            for line in mergedHorizontal {
                var matchedClusterIndex: Int?
                var bestVerticalGap = CGFloat.greatestFiniteMagnitude

                for idx in clusters.indices {
                    guard let lastInCluster = clusters[idx].last else { continue }
                    let clusterUnion = clusters[idx].reduce(lastInCluster.screenNormalizedBox) {
                        $0.union($1.screenNormalizedBox)
                    }
                    if shouldMergeVertically(
                        previousLine: lastInCluster,
                        clusterUnion: clusterUnion,
                        nextLine: line,
                        options: options
                    ) {
                        let gap = max(0, line.screenNormalizedBox.minY - lastInCluster.screenNormalizedBox.maxY)
                        if gap < bestVerticalGap {
                            bestVerticalGap = gap
                            matchedClusterIndex = idx
                        }
                    }
                }

                if let matchedClusterIndex {
                    clusters[matchedClusterIndex].append(line)
                } else {
                    clusters.append([line])
                }
            }

            // Step 4: materialize grouped blocks, bounded per screen.
            var screenBlocks: [RBGroupedTextBlock] = []
            for (index, cluster) in clusters.prefix(options.maxBlocksPerScreen).enumerated() {
                var text = cluster[0].text.trimmingCharacters(in: .whitespacesAndNewlines)
                var unionBox = cluster[0].screenNormalizedBox
                var confSum = cluster[0].confidence
                for line in cluster.dropFirst() {
                    text = joinFragments(text, line.text, sameLine: false)
                    unionBox = unionBox.union(line.screenNormalizedBox)
                    confSum += line.confidence
                }
                let avgConf = confSum / Float(cluster.count)
                let overlayBox = mapScreenBoxToOverlay(
                    screenBox: unionBox,
                    screenOutputRect: screenOutputRect
                )
                let block = RBGroupedTextBlock(
                    id: "s\(screenIndex)_b\(index)",
                    text: text,
                    averageConfidence: avgConf,
                    screenNormalizedBox: unionBox,
                    overlayNormalizedBox: overlayBox,
                    screenIndex: screenIndex,
                    screenOutputRect: screenOutputRect,
                    lineCount: cluster.count
                )
                screenBlocks.append(block)
            }
            allBlocks.append(contentsOf: screenBlocks)
        }

        return allBlocks
    }

    private static func shouldJoinSameRow(_ left: RBRecognizedLine, _ right: RBRecognizedLine) -> Bool {
        let lb = left.screenNormalizedBox
        let rb = right.screenNormalizedBox
        let minH = min(lb.height, rb.height)
        let maxH = max(lb.height, rb.height)
        guard minH > 0, maxH / minH <= 1.65 else { return false }
        // Vertical overlap must be substantial (> 55% of shorter line).
        let overlapY = min(lb.maxY, rb.maxY) - max(lb.minY, rb.minY)
        guard overlapY >= minH * 0.55 else { return false }
        // Horizontal gap must be small (word spacing, not two distant columns).
        let gapX = rb.minX - lb.maxX
        let maxWordGap = max(minH * 1.15, 0.025)
        return gapX >= -minH * 0.35 && gapX <= maxWordGap
    }

    private static func shouldMergeVertically(
        previousLine: RBRecognizedLine,
        clusterUnion: CGRect,
        nextLine: RBRecognizedLine,
        options: Options
    ) -> Bool {
        let pb = previousLine.screenNormalizedBox
        let nb = nextLine.screenNormalizedBox

        let minH = min(pb.height, nb.height)
        let maxH = max(pb.height, nb.height)
        guard minH > 0, maxH / minH <= options.maxHeightRatio else { return false }

        // Next line must sit below previous line (or slightly overlapping vertically).
        let verticalGap = nb.minY - pb.maxY
        guard verticalGap >= -minH * 0.35 else { return false }
        let maxAllowedGap = maxH * options.maxVerticalGapFactor
        guard verticalGap <= maxAllowedGap else { return false }

        // Horizontal relationship: either substantial horizontal overlap OR closely aligned left/center edges
        // (short trailing line of a dialogue paragraph).
        let overlapX = min(clusterUnion.maxX, nb.maxX) - max(clusterUnion.minX, nb.minX)
        let minW = min(clusterUnion.width, nb.width)
        let hasOverlap = minW > 0 && (overlapX / minW) >= 0.30
        let leftAligned = abs(clusterUnion.minX - nb.minX) <= options.minHorizontalOverlapOrMargin
        let centerAligned = abs(clusterUnion.midX - nb.midX) <= options.minHorizontalOverlapOrMargin * 1.5

        // Guard against merging distinct left/right columns with zero overlap.
        if overlapX < -0.02 {
            return false
        }
        return hasOverlap || leftAligned || centerAligned
    }

    /// Joins two text fragments using script-aware spacing (no artificial space inside CJK text,
    /// de-hyphenates soft line breaks in Latin languages).
    public static func joinFragments(_ first: String, _ second: String, sameLine: Bool) -> String {
        let a = first.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = second.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !a.isEmpty else { return b }
        guard !b.isEmpty else { return a }

        if !sameLine, a.hasSuffix("-"), !a.hasSuffix("--"),
           let firstScalar = b.unicodeScalars.first, CharacterSet.letters.contains(firstScalar)
        {
            return String(a.dropLast()) + b
        }

        if let lastA = a.unicodeScalars.last, let firstB = b.unicodeScalars.first,
           isCJKScalar(lastA) || isCJKScalar(firstB)
        {
            return a + b
        }
        return "\(a) \(b)"
    }

    public static func isCJKScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x31F0...0x31FF, // Katakana Phonetic Extensions
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xAC00...0xD7AF, // Hangul Syllables
             0x1100...0x11FF, // Hangul Jamo
             0x3000...0x303F, // CJK Symbols & Punctuation
             0xFF01...0xFF60: // Fullwidth Forms
            return true
        default:
            return false
        }
    }
}
