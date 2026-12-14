import CoreGraphics
import Foundation

/// Temporal stabilizer preventing overlay flicker and bounding-box micro-jitter across OCR passes.
/// - Matches incoming blocks against active blocks using screen index, IoU overlap, and text similarity.
/// - Smooths tiny OCR bounding-box jitter while snapping instantly on major position or dialogue changes.
/// - Preserves stable IDs so UIKit reuses existing bubble views smoothly.
/// - Holds active blocks for `graceMissingPasses` before removing them to suppress single-pass OCR drops.
public struct RBTranslationStabilizer: Sendable {
    private struct TrackedEntry: Sendable {
        var block: RBTranslatedTextBlock
        var missingPasses: Int
    }

    public let graceMissingPasses: Int
    public let minIoUToMatch: CGFloat
    public let jitterBlendFactor: CGFloat
    public let snapDeltaThreshold: CGFloat
    /// Number of translation changes on a high-similarity stable source during the most recent `update`.
    public private(set) var lastStableTranslationChanges: Int = 0

    private var tracked: [TrackedEntry] = []
    private var nextSequenceID: UInt64 = 1

    public init(
        graceMissingPasses: Int = 1,
        minIoUToMatch: CGFloat = 0.28,
        jitterBlendFactor: CGFloat = 0.35,
        snapDeltaThreshold: CGFloat = 0.045
    ) {
        self.graceMissingPasses = max(0, graceMissingPasses)
        self.minIoUToMatch = minIoUToMatch
        self.jitterBlendFactor = jitterBlendFactor
        self.snapDeltaThreshold = snapDeltaThreshold
    }

    public mutating func reset() {
        tracked.removeAll(keepingCapacity: false)
        lastStableTranslationChanges = 0
    }

    public mutating func update(
        with incoming: [RBTranslatedTextBlock],
        clearImmediatelyOnEmpty: Bool = false,
        forceReplace: Bool = false,
        replaceProvisional: Bool = false
    ) -> [RBTranslatedTextBlock] {
        lastStableTranslationChanges = 0
        if incoming.isEmpty && clearImmediatelyOnEmpty {
            tracked.removeAll(keepingCapacity: false)
            return []
        }

        var usedTrackedIndices = Set<Int>()
        var nextTracked: [TrackedEntry] = []

        for candidate in incoming {
            if let matchIdx = bestMatchIndex(for: candidate, excluding: usedTrackedIndices) {
                usedTrackedIndices.insert(matchIdx)
                let previous = tracked[matchIdx].block
                let prevNorm = normalizedComparison(previous.sourceText)
                let candNorm = normalizedComparison(candidate.sourceText)
                let sameText = (prevNorm == candNorm)
                let similarity = sameText ? 1.0 : Self.textSimilarity(prevNorm, candNorm)
                let iouScore = Self.iou(previous.overlayNormalizedBox, candidate.overlayNormalizedBox)

                let prevDigits = Self.digitSequences(in: prevNorm)
                let candDigits = Self.digitSequences(in: candNorm)
                let isCleanNumericLabelChange = previous.lineCount <= 1
                    && candidate.lineCount <= 1
                    && !prevDigits.isEmpty
                    && !candDigits.isEmpty
                    && prevDigits != candDigits
                    && candidate.qualityScore >= max(0.72, previous.qualityScore - 0.04)

                // Quality-gated stability lock:
                // 1. Identical source text ALWAYS keeps the already-validated translation (zero churn).
                // 2. Never let a shorter partial/truncated OCR subset overwrite a clean complete translation.
                // 3. Protect validated single-word UI labels against transient same-prefix OCR confusion (e.g. `STOCK` -> `STOP`).
                // 4. When an RPG dialogue box scrolls to new lines (even carrying 2-4 previous lines over),
                //    always replace with the new settled reading instead of locking onto the old page.
                // 5. When replacing a provisional mid-scroll pass (`replaceProvisional`), accept a
                //    genuinely more complete or cleaner settled reading, but NEVER let a degraded/shorter
                //    OCR pass overwrite a clean complete translation!
                // 6. On high-similarity OCR jitter (e.g. punctuation drift or single-char noise on the
                //    same static dialogue), keep the existing translation unless the new reading is
                //    strictly more complete, a clean numeric label switch (`Slot 1` -> `Slot 2`), OR meaningfully higher quality/confidence.
                // 7. Even when heavy OCR corruption drops similarity into [0.35, 0.65), NEVER let a
                //    low-quality corrupted pass overwrite a clean previously validated dialogue!
                let keepPreviousText: Bool
                if sameText && !forceReplace {
                    keepPreviousText = true
                } else if !forceReplace
                    && previous.qualityScore >= 0.65
                    && Self.isTruncatedSubsetOfPrevious(previous: prevNorm, candidate: candNorm)
                {
                    keepPreviousText = true
                } else if !forceReplace
                    && Self.isTransientSingleWordPrefixConfusion(
                        previous: previous,
                        candidate: candidate,
                        prevNorm: prevNorm,
                        candNorm: candNorm,
                        iouScore: iouScore,
                        similarity: similarity
                    )
                {
                    keepPreviousText = true
                } else if !forceReplace
                    && Self.isScrolledOrDifferentDialogue(previous: prevNorm, candidate: candNorm)
                    && candidate.qualityScore >= 0.62
                {
                    keepPreviousText = false
                } else if replaceProvisional && !forceReplace {
                    let nearIdenticalStableLock = similarity >= 0.85
                        && abs(candNorm.count - prevNorm.count) <= 3
                        && previous.qualityScore >= 0.74
                        && candidate.qualityScore <= previous.qualityScore + 0.05
                    let degradedProvisionalFollowup = (candNorm.count + 4 < prevNorm.count && candidate.qualityScore <= previous.qualityScore + 0.04)
                        || (previous.qualityScore >= 0.78 && candidate.qualityScore < previous.qualityScore - 0.10)
                    keepPreviousText = degradedProvisionalFollowup || nearIdenticalStableLock
                } else if !forceReplace && !sameText && similarity >= 0.65 && !isCleanNumericLabelChange {
                    let isSingleNameOrGlyphDrift = similarity >= 0.85 && abs(candNorm.count - prevNorm.count) <= 2
                    let candidateMoreComplete = candNorm.count >= prevNorm.count + 4
                        && candidate.qualityScore + 0.06 >= previous.qualityScore
                    let candidateStrictlyBetter = isSingleNameOrGlyphDrift
                        ? (candidate.qualityScore > previous.qualityScore + 0.08)
                        : (candidate.qualityScore > previous.qualityScore + 0.06
                            || candidate.confidence > previous.confidence + 0.08)
                    keepPreviousText = !candidateMoreComplete && !candidateStrictlyBetter
                } else if !forceReplace && !sameText && similarity >= 0.35
                    && previous.qualityScore >= 0.75 && candidate.qualityScore < 0.60
                {
                    keepPreviousText = true
                } else {
                    keepPreviousText = false
                }

                if !keepPreviousText && similarity >= 0.78
                    && normalizedComparison(previous.translatedText) != normalizedComparison(candidate.translatedText)
                {
                    lastStableTranslationChanges += 1
                }

                let effectiveSource = keepPreviousText ? previous.sourceText : candidate.sourceText
                let effectiveTranslated = keepPreviousText ? previous.translatedText : candidate.translatedText
                let effectiveConfidence = keepPreviousText
                    ? max(previous.confidence, candidate.confidence)
                    : candidate.confidence
                let effectiveQuality = keepPreviousText
                    ? max(previous.qualityScore, candidate.qualityScore)
                    : candidate.qualityScore
                let effectiveLineCount = keepPreviousText ? previous.lineCount : candidate.lineCount
                let effectiveFromCache = keepPreviousText ? previous.fromCache : candidate.fromCache
                let effectiveAlignment = keepPreviousText ? previous.textAlignment : candidate.textAlignment
                let effectiveMenuGroup = candidate.menuGroupID ?? previous.menuGroupID
                let smoothedBox: CGRect
                let smoothedSourceBox: CGRect
                if sameText {
                    smoothedBox = smoothRect(from: previous.overlayNormalizedBox, to: candidate.overlayNormalizedBox)
                    smoothedSourceBox = smoothRect(from: previous.sourceNormalizedBox, to: candidate.sourceNormalizedBox)
                } else if keepPreviousText {
                    // Never shrink a validated complete dialogue/menu box toward a truncated follow-up.
                    smoothedBox = previous.overlayNormalizedBox
                    smoothedSourceBox = previous.sourceNormalizedBox
                } else {
                    smoothedBox = candidate.overlayNormalizedBox
                    smoothedSourceBox = candidate.sourceNormalizedBox
                }

                let merged = RBTranslatedTextBlock(
                    stableID: previous.stableID,
                    sourceText: effectiveSource,
                    translatedText: effectiveTranslated,
                    targetLanguage: candidate.targetLanguage,
                    isRightToLeft: candidate.isRightToLeft,
                    overlayNormalizedBox: smoothedBox,
                    screenIndex: candidate.screenIndex,
                    screenOutputRect: candidate.screenOutputRect,
                    lineCount: effectiveLineCount,
                    fromCache: effectiveFromCache,
                    confidence: effectiveConfidence,
                    sourceNormalizedBox: smoothedSourceBox,
                    textAlignment: effectiveAlignment,
                    qualityScore: effectiveQuality,
                    menuGroupID: effectiveMenuGroup
                )
                nextTracked.append(TrackedEntry(block: merged, missingPasses: 0))
            } else {
                let assignedID = "rt_\(nextSequenceID)"
                nextSequenceID &+= 1
                let fresh = RBTranslatedTextBlock(
                    stableID: assignedID,
                    sourceText: candidate.sourceText,
                    translatedText: candidate.translatedText,
                    targetLanguage: candidate.targetLanguage,
                    isRightToLeft: candidate.isRightToLeft,
                    overlayNormalizedBox: candidate.overlayNormalizedBox,
                    screenIndex: candidate.screenIndex,
                    screenOutputRect: candidate.screenOutputRect,
                    lineCount: candidate.lineCount,
                    fromCache: candidate.fromCache,
                    confidence: candidate.confidence,
                    sourceNormalizedBox: candidate.sourceNormalizedBox,
                    textAlignment: candidate.textAlignment,
                    qualityScore: candidate.qualityScore,
                    menuGroupID: candidate.menuGroupID
                )
                nextTracked.append(TrackedEntry(block: fresh, missingPasses: 0))
            }
        }

        // Keep unmatched previous entries briefly during transient OCR hiccups ONLY when:
        // - this pass is NOT an authoritative replacement (`forceReplace` or scene cut / post-settle
        //   `clearImmediatelyOnEmpty`), AND
        // - no incoming block overlaps or contains them (using both IoU and intersection-over-min-area
        //   so split/resized dialogue blocks never leave ghost boxes stacked underneath or on top).
        if !forceReplace && !clearImmediatelyOnEmpty {
            for (idx, entry) in tracked.enumerated() where !usedTrackedIndices.contains(idx) {
                let nextMissing = entry.missingPasses + 1
                guard nextMissing <= graceMissingPasses else { continue }
                let occluded = incoming.contains {
                    $0.screenIndex == entry.block.screenIndex
                        && (Self.iou($0.overlayNormalizedBox, entry.block.overlayNormalizedBox) >= 0.15
                            || Self.overlapRatio($0.overlayNormalizedBox, entry.block.overlayNormalizedBox) >= 0.22)
                }
                if !occluded {
                    nextTracked.append(TrackedEntry(block: entry.block, missingPasses: nextMissing))
                }
            }
        }

        // Hard non-overlap invariant: never emit two stacked/overlapping bubbles on the same screen.
        tracked = deduplicateOverlappingEntries(nextTracked)
        return tracked.map(\.block)
    }

    private func deduplicateOverlappingEntries(_ entries: [TrackedEntry]) -> [TrackedEntry] {
        guard entries.count > 1 else { return entries }
        var kept: [TrackedEntry] = []
        // Prioritize active (missingPasses == 0), then larger text coverage / confidence.
        let ordered = entries.sorted { a, b in
            if a.missingPasses != b.missingPasses {
                return a.missingPasses < b.missingPasses
            }
            let areaA = a.block.overlayNormalizedBox.width * a.block.overlayNormalizedBox.height
            let areaB = b.block.overlayNormalizedBox.width * b.block.overlayNormalizedBox.height
            if abs(areaA - areaB) > 0.002 {
                return areaA > areaB
            }
            return a.block.confidence > b.block.confidence
        }
        for entry in ordered {
            let overlapsKept = kept.contains { existing in
                existing.block.screenIndex == entry.block.screenIndex
                    && Self.overlapRatio(existing.block.overlayNormalizedBox, entry.block.overlayNormalizedBox) >= 0.25
            }
            if !overlapsKept {
                kept.append(entry)
            }
        }
        // Restore strict transitive reading order (screenIndex -> visual row top-to-bottom -> left-to-right)
        // so both `.overlay` and `.subtitles` ALWAYS preserve the exact original sequence without
        // non-transitive comparator inversions.
        let byScreen = Dictionary(grouping: kept, by: \.block.screenIndex)
        var result: [TrackedEntry] = []
        result.reserveCapacity(kept.count)
        for screenIndex in byScreen.keys.sorted() {
            guard let screenEntries = byScreen[screenIndex] else { continue }
            let byY = screenEntries.sorted { a, b in
                let ba = a.block.overlayNormalizedBox
                let bb = b.block.overlayNormalizedBox
                if abs(ba.midY - bb.midY) > 0.0001 {
                    return ba.midY < bb.midY
                }
                if abs(ba.minX - bb.minX) > 0.0001 {
                    return ba.minX < bb.minX
                }
                return ba.minY < bb.minY
            }
            var rows: [(anchorBox: CGRect, items: [TrackedEntry])] = []
            rows.reserveCapacity(byY.count)
            for entry in byY {
                let eb = entry.block.overlayNormalizedBox
                if let lastIdx = rows.indices.last {
                    let anchor = rows[lastIdx].anchorBox
                    let sameRowY = RBTranslationTextGrouper.areBoxesOnSameVisualRow(anchor, eb)
                    let overlapsHorizontally = rows[lastIdx].items.contains { existing in
                        let ob = existing.block.overlayNormalizedBox
                        let ox = min(ob.maxX, eb.maxX) - max(ob.minX, eb.minX)
                        let minW = min(ob.width, eb.width)
                        return minW > 0 && ox > minW * 0.20
                    }
                    if sameRowY && !overlapsHorizontally {
                        rows[lastIdx].items.append(entry)
                        continue
                    }
                }
                rows.append((anchorBox: eb, items: [entry]))
            }
            for row in rows {
                let sortedRow = row.items.sorted { a, b in
                    let ba = a.block.overlayNormalizedBox
                    let bb = b.block.overlayNormalizedBox
                    if abs(ba.minX - bb.minX) > 0.0001 {
                        return ba.minX < bb.minX
                    }
                    return ba.minY < bb.minY
                }
                result.append(contentsOf: sortedRow)
            }
        }
        return result
    }

    private func bestMatchIndex(for candidate: RBTranslatedTextBlock, excluding used: Set<Int>) -> Int? {
        var bestIndex: Int?
        var bestScore: Double = 0.0
        let candNorm = normalizedComparison(candidate.sourceText)

        for (idx, entry) in tracked.enumerated() where !used.contains(idx) {
            guard entry.block.screenIndex == candidate.screenIndex else { continue }
            let iouScore = Double(Self.iou(entry.block.overlayNormalizedBox, candidate.overlayNormalizedBox))
            let containment = Double(Self.overlapRatio(entry.block.overlayNormalizedBox, candidate.overlayNormalizedBox))
            let prevNorm = normalizedComparison(entry.block.sourceText)
            let sameText = (prevNorm == candNorm)
            let sim = sameText ? 1.0 : Self.textSimilarity(prevNorm, candNorm)
            let centerDist = hypot(
                entry.block.overlayNormalizedBox.midX - candidate.overlayNormalizedBox.midX,
                entry.block.overlayNormalizedBox.midY - candidate.overlayNormalizedBox.midY
            )

            let matches = iouScore >= Double(minIoUToMatch)
                || containment >= 0.48
                || (sameText && centerDist <= 0.08)
                || (containment >= 0.25 && sim >= 0.55)
            guard matches else {
                continue
            }
            let score = iouScore + containment * 0.45 + sim * 0.40 + (sameText ? 0.50 : 0.0)
            if score > bestScore {
                bestScore = score
                bestIndex = idx
            }
        }
        return bestIndex
    }

    private func smoothRect(from old: CGRect, to target: CGRect) -> CGRect {
        let maxDelta = max(
            abs(old.origin.x - target.origin.x),
            abs(old.origin.y - target.origin.y),
            abs(old.size.width - target.size.width),
            abs(old.size.height - target.size.height)
        )
        if maxDelta >= snapDeltaThreshold {
            return target
        }
        let alpha = jitterBlendFactor
        return CGRect(
            x: old.origin.x + (target.origin.x - old.origin.x) * alpha,
            y: old.origin.y + (target.origin.y - old.origin.y) * alpha,
            width: old.size.width + (target.size.width - old.size.width) * alpha,
            height: old.size.height + (target.size.height - old.size.height) * alpha
        )
    }

    private func normalizedComparison(_ text: String) -> String {
        RBTranslationCache.normalizeTextForKey(text).lowercased()
    }

    private static func digitSequences(in text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for ch in text {
            if ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                result.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }

    private static func normalizedSingleWordToken(_ normalized: String) -> String? {
        let trimmed = normalized
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines))
        guard trimmed.count >= 4,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNumber })
        else {
            return nil
        }
        return trimmed
    }

    private static func isTransientSingleWordPrefixConfusion(
        previous: RBTranslatedTextBlock,
        candidate: RBTranslatedTextBlock,
        prevNorm: String,
        candNorm: String,
        iouScore: CGFloat,
        similarity: Double
    ) -> Bool {
        guard previous.lineCount == 1,
              candidate.lineCount == 1,
              previous.qualityScore >= 0.78,
              iouScore >= 0.55,
              candidate.confidence <= previous.confidence + 0.04,
              candidate.qualityScore <= previous.qualityScore + 0.04,
              let prevWord = normalizedSingleWordToken(prevNorm),
              let candWord = normalizedSingleWordToken(candNorm),
              prevWord != candWord
        else {
            return false
        }
        guard max(similarity, Self.textSimilarity(prevWord, candWord)) >= 0.50 else {
            return false
        }
        return zip(prevWord, candWord).prefix { $0 == $1 }.count >= 3
    }

    private static func normalizedWordTokens(_ text: String) -> [String] {
        let norm = RBTranslationCache.normalizeTextForKey(text).lowercased()
        let hasCJK = norm.unicodeScalars.contains(where: RBTranslationTextGrouper.isCJKScalar)
        if !hasCJK {
            let rawTokens = norm.split { ch in
                !(ch.isLetter || ch.isNumber)
            }
            return rawTokens.compactMap { sub in
                let s = String(sub)
                return s.count >= 2 ? s : nil
            }
        }

        // Script-aware tokenization for Japanese / Chinese / Korean dialogues without spaces:
        // emit 2-char overlapping CJK shingles alongside any Latin/numeric runs so scrolled CJK
        // dialogue pages and truncated carry-over detection work accurately.
        var tokens: [String] = []
        var cjkRun: [Character] = []
        var latinRun = ""

        func flushCJKRun() {
            guard !cjkRun.isEmpty else { return }
            if cjkRun.count == 1 {
                tokens.append(String(cjkRun[0]))
            } else {
                for i in 0..<(cjkRun.count - 1) {
                    tokens.append(String([cjkRun[i], cjkRun[i + 1]]))
                }
            }
            cjkRun.removeAll(keepingCapacity: true)
        }

        func flushLatinRun() {
            if latinRun.count >= 2 {
                tokens.append(latinRun)
            }
            latinRun.removeAll(keepingCapacity: true)
        }

        for ch in norm {
            let scalars = ch.unicodeScalars
            if scalars.count == 1, let s = scalars.first, RBTranslationTextGrouper.isCJKScalar(s) {
                flushLatinRun()
                // Ignore CJK punctuation marks so only semantic characters form dialogue shingles.
                let isPunct = (s.value >= 0x3000 && s.value <= 0x303F) || (s.value >= 0xFF01 && s.value <= 0xFF0F)
                if !isPunct {
                    cjkRun.append(ch)
                } else {
                    flushCJKRun()
                }
            } else if ch.isLetter || ch.isNumber {
                flushCJKRun()
                latinRun.append(ch)
            } else {
                flushCJKRun()
                flushLatinRun()
            }
        }
        flushCJKRun()
        flushLatinRun()
        return tokens
    }

    private static func boundedEditDistance(_ a: String, _ b: String, limit: Int = 2) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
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

    private static func tokenPairDiffCount(_ a: [String], _ b: [String]) -> Int {
        let minCount = min(a.count, b.count)
        let commonPrefix = zip(a, b).prefix { $0 == $1 }.count
        var freqA: [String: Int] = [:]
        for tok in a { freqA[tok, default: 0] += 1 }
        var matched = 0
        for tok in b {
            if let rem = freqA[tok], rem > 0 {
                matched += 1
                freqA[tok] = rem - 1
            }
        }
        let bagDiff = max(a.count, b.count) - matched
        let lengthGap = abs(a.count - b.count)
        return max(bagDiff, lengthGap + (minCount - min(minCount, commonPrefix) > 2 ? 1 : 0))
    }

    /// Returns true when an RPG dialogue box genuinely scrolled or advanced to a new page even though
    /// several carry-over lines from the previous page remain on screen (preventing carry-over similarity
    /// from blocking translation of the new dialogue).
    public static func isScrolledOrDifferentDialogue(previous: String, candidate: String) -> Bool {
        let prevWords = normalizedWordTokens(previous)
        let candWords = normalizedWordTokens(candidate)
        guard prevWords.count >= 4, candWords.count >= 4 else { return false }

        let prevOpen = Array(prevWords.prefix(2))
        let candOpen = Array(candWords.prefix(2))
        let openHasOverlap = prevOpen.contains { candOpen.contains($0) }
        if !openHasOverlap && tokenPairDiffCount(prevWords, candWords) >= 2 {
            // Wait: if candidate is purely a truncated tail fragment of previous (no new words at end),
            // let `isTruncatedSubsetOfPrevious` guard it instead of classifying as a scrolled new page.
            if !isTruncatedSubsetOfPrevious(previous: previous, candidate: candidate) {
                return true
            }
        }

        let prevClose = Array(prevWords.suffix(2))
        let candClose = Array(candWords.suffix(2))
        let closeHasOverlap = prevClose.contains { candClose.contains($0) }
        if !closeHasOverlap {
            let closeIsSingleCharTypo = zip(prevClose, candClose).allSatisfy { p, c in
                boundedEditDistance(p, c, limit: 1) <= 1
            }
            if !closeIsSingleCharTypo {
                return true
            }
        }
        return false
    }

    private static func isTruncatedSubsetOfPrevious(previous: String, candidate: String) -> Bool {
        let prevNorm = RBTranslationCache.normalizeTextForKey(previous).lowercased()
        let candNorm = RBTranslationCache.normalizeTextForKey(candidate).lowercased()
        guard candNorm.count + 8 < prevNorm.count else { return false }
        let prevWords = normalizedWordTokens(previous)
        let candWords = normalizedWordTokens(candidate)
        guard candWords.count >= 2, candWords.count < prevWords.count else { return false }

        var prevIndex = 0
        var inOrderMatches = 0
        for cw in candWords {
            var search = prevIndex
            var found = false
            while search < prevWords.count {
                if prevWords[search] == cw || (cw.count >= 4 && boundedEditDistance(prevWords[search], cw, limit: 1) <= 1) {
                    inOrderMatches += 1
                    prevIndex = search + 1
                    found = true
                    break
                }
                search += 1
            }
            if !found && prevWords.contains(cw) {
                inOrderMatches += 1
            }
        }
        return Double(inOrderMatches) / Double(candWords.count) >= 0.75
    }

    /// Character-bigram Sørensen–Dice similarity in `[0, 1]`, script-agnostic (Latin, CJK, Cyrillic, Arabic).
    public static func textSimilarity(_ a: String, _ b: String) -> Double {
        let sa = RBTranslationCache.normalizeTextForKey(a).lowercased()
        let sb = RBTranslationCache.normalizeTextForKey(b).lowercased()
        if sa == sb { return 1.0 }
        let charsA = Array(sa)
        let charsB = Array(sb)
        if charsA.isEmpty || charsB.isEmpty { return 0.0 }
        if charsA.count < 2 || charsB.count < 2 {
            return sa == sb ? 1.0 : 0.0
        }
        var countsA: [String: Int] = [:]
        countsA.reserveCapacity(charsA.count - 1)
        for i in 0..<(charsA.count - 1) {
            let key = String([charsA[i], charsA[i + 1]])
            countsA[key, default: 0] += 1
        }
        var intersection = 0
        for i in 0..<(charsB.count - 1) {
            let key = String([charsB[i], charsB[i + 1]])
            if let remaining = countsA[key], remaining > 0 {
                intersection += 1
                countsA[key] = remaining - 1
            }
        }
        let total = (charsA.count - 1) + (charsB.count - 1)
        return total > 0 ? (2.0 * Double(intersection)) / Double(total) : 0.0
    }

    /// Intersection divided by the smaller box area (`[0, 1]`), catching containment and partial overlap
    /// even when a 1-line block sits inside a 4-line dialogue box (where standard IoU would be < 0.25).
    public static func overlapRatio(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return 0
        }
        let minArea = min(a.width * a.height, b.width * b.height)
        guard minArea > 0 else { return 0 }
        return (intersection.width * intersection.height) / minArea
    }

    public static func iou(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else {
            return 0
        }
        let interArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }
}
