import CoreGraphics
import CoreVideo
import Foundation

/// Lightweight visual change detector sampling a 16x16 luma signature grid across the captured frame
/// (and specifically across active text regions of interest) to skip redundant Vision OCR passes
/// whenever the on-screen dialogue/menu has not meaningfully changed.
public struct RBTranslationChangeDetector: Sendable {
    public struct Signature: Sendable, Equatable {
        public let grid: [UInt8]
        public let gridWidth: Int
        public let gridHeight: Int

        public init(grid: [UInt8], gridWidth: Int, gridHeight: Int) {
            self.grid = grid
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
        }

        /// True when the entire sampled frame is uniformly dark (e.g. black transition / fade / loading screen).
        public var isUniformDark: Bool {
            guard !grid.isEmpty else { return false }
            var maxLuma: UInt8 = 0
            for v in grid where v > maxLuma {
                maxLuma = v
            }
            return maxLuma <= 14
        }
    }

    public struct Evaluation: Sendable, Equatable {
        public let changed: Bool
        public let majorSceneCut: Bool
        public let isUniformDark: Bool
    }

    public let gridWidth: Int
    public let gridHeight: Int
    /// Mean absolute luma difference (0...255) over the full frame required to mark as changed.
    public let fullFrameThreshold: Double
    /// Mean absolute luma difference inside previously active text regions required to re-OCR.
    public let roiThreshold: Double
    /// Per-cell delta threshold required to trigger on localized text boxes.
    public let localizedCellDeltaThreshold: UInt8
    public let minLocalizedChangedCells: Int
    /// Mean absolute luma jump considered a scene cut (clears stale subtitles immediately on empty OCR).
    public let sceneCutThreshold: Double

    private var lastSignature: Signature?

    public init(
        gridWidth: Int = 16,
        gridHeight: Int = 16,
        fullFrameThreshold: Double = 3.2,
        roiThreshold: Double = 2.4,
        localizedCellDeltaThreshold: UInt8 = 10,
        minLocalizedChangedCells: Int = 4,
        sceneCutThreshold: Double = 18.0
    ) {
        self.gridWidth = max(4, gridWidth)
        self.gridHeight = max(4, gridHeight)
        self.fullFrameThreshold = fullFrameThreshold
        self.roiThreshold = roiThreshold
        self.localizedCellDeltaThreshold = localizedCellDeltaThreshold
        self.minLocalizedChangedCells = max(1, minLocalizedChangedCells)
        self.sceneCutThreshold = sceneCutThreshold
    }

    public mutating func reset() {
        lastSignature = nil
    }

    /// Evaluates whether the new signature differs enough from the previous accepted signature.
    /// When `force` is true (e.g. manual translation or layout change), always returns true and updates state.
    public mutating func evaluateAndCommit(
        signature: Signature,
        activeNormalizedROIs: [CGRect] = [],
        force: Bool = false
    ) -> Bool {
        evaluateDetailedAndCommit(
            signature: signature,
            activeNormalizedROIs: activeNormalizedROIs,
            force: force
        ).changed
    }

    /// Evaluates visual delta plus scene-cut / black-transition flags so the overlay drops stale
    /// bubbles immediately when a title screen or dialogue box disappears.
    public mutating func evaluateDetailedAndCommit(
        signature: Signature,
        activeNormalizedROIs: [CGRect] = [],
        force: Bool = false
    ) -> Evaluation {
        let dark = signature.isUniformDark
        defer { lastSignature = signature }

        guard let previous = lastSignature,
              previous.grid.count == signature.grid.count,
              previous.gridWidth == signature.gridWidth,
              previous.gridHeight == signature.gridHeight
        else {
            return Evaluation(changed: true, majorSceneCut: dark, isUniformDark: dark)
        }

        let meanDiff = Self.meanAbsoluteDiff(previous: previous, current: signature)
        let sceneCut = dark || meanDiff >= sceneCutThreshold
        if force {
            return Evaluation(changed: true, majorSceneCut: sceneCut, isUniformDark: dark)
        }
        let changed = Self.hasMeaningfulChange(
            previous: previous,
            current: signature,
            activeNormalizedROIs: activeNormalizedROIs,
            fullFrameThreshold: fullFrameThreshold,
            roiThreshold: roiThreshold,
            localizedCellDeltaThreshold: localizedCellDeltaThreshold,
            minLocalizedChangedCells: minLocalizedChangedCells
        )
        return Evaluation(changed: changed, majorSceneCut: sceneCut, isUniformDark: dark)
    }

    public static func meanAbsoluteDiff(previous: Signature, current: Signature) -> Double {
        let count = min(previous.grid.count, current.grid.count)
        guard count > 0 else { return 0 }
        var total = 0
        for index in 0..<count {
            total += abs(Int(current.grid[index]) - Int(previous.grid[index]))
        }
        return Double(total) / Double(count)
    }

    public static func hasMeaningfulChange(
        previous: Signature,
        current: Signature,
        activeNormalizedROIs: [CGRect],
        fullFrameThreshold: Double = 3.2,
        roiThreshold: Double = 2.4,
        localizedCellDeltaThreshold: UInt8 = 10,
        minLocalizedChangedCells: Int = 4
    ) -> Bool {
        let count = min(previous.grid.count, current.grid.count)
        guard count > 0 else { return true }

        var totalDiff = 0
        var changedCells = 0
        for index in 0..<count {
            let delta = abs(Int(current.grid[index]) - Int(previous.grid[index]))
            totalDiff += delta
            if delta >= Int(localizedCellDeltaThreshold) {
                changedCells += 1
            }
        }

        let meanFullDiff = Double(totalDiff) / Double(count)
        if meanFullDiff >= fullFrameThreshold || changedCells >= minLocalizedChangedCells {
            return true
        }

        if !activeNormalizedROIs.isEmpty {
            var roiDiff = 0
            var roiSamples = 0
            let gw = current.gridWidth
            let gh = current.gridHeight
            for roi in activeNormalizedROIs {
                let minX = max(0, min(gw - 1, Int(floor(roi.minX * CGFloat(gw)))))
                let maxX = max(0, min(gw - 1, Int(ceil(roi.maxX * CGFloat(gw))) - 1))
                let minY = max(0, min(gh - 1, Int(floor(roi.minY * CGFloat(gh)))))
                let maxY = max(0, min(gh - 1, Int(ceil(roi.maxY * CGFloat(gh))) - 1))
                guard minX <= maxX, minY <= maxY else { continue }
                for gy in minY...maxY {
                    for gx in minX...maxX {
                        let idx = gy * gw + gx
                        if idx < count {
                            roiDiff += abs(Int(current.grid[idx]) - Int(previous.grid[idx]))
                            roiSamples += 1
                        }
                    }
                }
            }
            if roiSamples > 0, (Double(roiDiff) / Double(roiSamples)) >= roiThreshold {
                return true
            }
        }

        return false
    }

    /// Computes a compact luma signature directly from a BGRA8 `CVPixelBuffer` without copying the full image.
    public func signature(from pixelBuffer: CVPixelBuffer) -> Signature? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        let ptr = baseAddress.assumingMemoryBound(to: UInt8.self)
        var grid = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        for gy in 0..<gridHeight {
            let py = min(height - 1, ((gy * 2 + 1) * height) / (gridHeight * 2))
            let rowOffset = py * bytesPerRow
            for gx in 0..<gridWidth {
                let px = min(width - 1, ((gx * 2 + 1) * width) / (gridWidth * 2))
                let pixelOffset = rowOffset + px * 4
                let b = Int(ptr[pixelOffset])
                let g = Int(ptr[pixelOffset + 1])
                let r = Int(ptr[pixelOffset + 2])
                // Fast integer Rec.601 luma approximation
                let luma = (r * 77 + g * 150 + b * 29) >> 8
                grid[gy * gridWidth + gx] = UInt8(clamping: luma)
            }
        }
        return Signature(grid: grid, gridWidth: gridWidth, gridHeight: gridHeight)
    }

    /// Computes a compact luma signature by drawing a `CGImage` into a tiny 16x16 grayscale bitmap context.
    public func signature(from cgImage: CGImage) -> Signature? {
        var grid = [UInt8](repeating: 0, count: gridWidth * gridHeight)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered = grid.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: gridWidth,
                      height: gridHeight,
                      bitsPerComponent: 8,
                      bytesPerRow: gridWidth,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight))
            return true
        }
        guard rendered else { return nil }
        return Signature(grid: grid, gridWidth: gridWidth, gridHeight: gridHeight)
    }
}
