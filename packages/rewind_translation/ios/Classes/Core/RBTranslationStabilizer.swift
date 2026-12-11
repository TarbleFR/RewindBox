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
    }

    public mutating func update(
        with incoming: [RBTranslatedTextBlock],
        clearImmediatelyOnEmpty: Bool = false
    ) -> [RBTranslatedTextBlock] {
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
                let sameText = normalizedComparison(previous.sourceText) == normalizedComparison(candidate.sourceText)
                let smoothedBox = sameText
                    ? smoothRect(from: previous.overlayNormalizedBox, to: candidate.overlayNormalizedBox)
                    : candidate.overlayNormalizedBox

                let merged = RBTranslatedTextBlock(
                    stableID: previous.stableID,
                    sourceText: candidate.sourceText,
                    translatedText: candidate.translatedText,
                    targetLanguage: candidate.targetLanguage,
                    isRightToLeft: candidate.isRightToLeft,
                    overlayNormalizedBox: smoothedBox,
                    screenIndex: candidate.screenIndex,
                    screenOutputRect: candidate.screenOutputRect,
                    lineCount: candidate.lineCount,
                    fromCache: candidate.fromCache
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
                    fromCache: candidate.fromCache
                )
                nextTracked.append(TrackedEntry(block: fresh, missingPasses: 0))
            }
        }

        // Keep unmatched previous entries briefly during transient OCR hiccups unless occluded by a new block.
        for (idx, entry) in tracked.enumerated() where !usedTrackedIndices.contains(idx) {
            let nextMissing = entry.missingPasses + 1
            guard nextMissing <= graceMissingPasses else { continue }
            let occluded = incoming.contains {
                $0.screenIndex == entry.block.screenIndex
                    && Self.iou($0.overlayNormalizedBox, entry.block.overlayNormalizedBox) >= 0.25
            }
            if !occluded {
                nextTracked.append(TrackedEntry(block: entry.block, missingPasses: nextMissing))
            }
        }

        tracked = nextTracked
        return tracked.map(\.block)
    }

    private func bestMatchIndex(for candidate: RBTranslatedTextBlock, excluding used: Set<Int>) -> Int? {
        var bestIndex: Int?
        var bestScore: Double = 0.0

        for (idx, entry) in tracked.enumerated() where !used.contains(idx) {
            guard entry.block.screenIndex == candidate.screenIndex else { continue }
            let overlap = Double(Self.iou(entry.block.overlayNormalizedBox, candidate.overlayNormalizedBox))
            let sameText = normalizedComparison(entry.block.sourceText) == normalizedComparison(candidate.sourceText)
            let centerDist = hypot(
                entry.block.overlayNormalizedBox.midX - candidate.overlayNormalizedBox.midX,
                entry.block.overlayNormalizedBox.midY - candidate.overlayNormalizedBox.midY
            )

            guard overlap >= Double(minIoUToMatch) || (sameText && centerDist <= 0.08) else {
                continue
            }
            let score = overlap + (sameText ? 0.5 : 0.0)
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
