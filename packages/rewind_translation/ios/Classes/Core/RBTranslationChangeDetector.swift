import CoreGraphics
import CoreVideo
import Foundation

/// Lightweight visual change detector sampling a 32x32 luma signature grid across the captured frame
/// (and specifically across individual active text regions of interest) to skip redundant Vision OCR passes
/// whenever on-screen dialogue/menus have not meaningfully changed — even when background sky, clouds, or
/// sprites animate continuously outside the text box.
public struct RBTranslationChangeDetector: Sendable {
    public struct Signature: Sendable, Equatable {
        public let grid: [UInt8]
        /// Per-cell peak luma (max over 3x3 sub-samples) capturing crisp thin bright glyphs over dark
        /// backgrounds so short retro words appearing/changing/disappearing are never missed.
        public let peakGrid: [UInt8]
        public let gridWidth: Int
        public let gridHeight: Int

        public init(grid: [UInt8], peakGrid: [UInt8] = [], gridWidth: Int, gridHeight: Int) {
            self.grid = grid
            self.peakGrid = peakGrid
            self.gridWidth = gridWidth
            self.gridHeight = gridHeight
        }

        /// True when the entire sampled frame is uniformly dark (e.g. black transition / fade / loading screen).
        public var isUniformDark: Bool {
            guard !grid.isEmpty else { return false }
            var maxLuma: UInt8 = 0
            if peakGrid.count == grid.count {
                for v in peakGrid where v > maxLuma {
                    maxLuma = v
                }
            } else {
                for v in grid where v > maxLuma {
                    maxLuma = v
                }
            }
            return maxLuma <= 14
        }
    }

    public struct Evaluation: Sendable, Equatable {
        public let changed: Bool
        public let majorSceneCut: Bool
        public let isUniformDark: Bool
    }

    public struct ROIChange: Sendable, Equatable {
        public let meanDiff: Double
        public let maxCellDiff: UInt8
        public let changedCells: Int
        public let sampleCount: Int
        /// True when the only changed cells inside a large multi-line box sit strictly along its
        /// bottom-center border (typical blinking `▼` RPG dialogue prompt indicator).
        public let isIsolatedBottomIndicatorBlink: Bool

        public init(
            meanDiff: Double,
            maxCellDiff: UInt8,
            changedCells: Int,
            sampleCount: Int,
            isIsolatedBottomIndicatorBlink: Bool = false
        ) {
            self.meanDiff = meanDiff
            self.maxCellDiff = maxCellDiff
            self.changedCells = changedCells
            self.sampleCount = sampleCount
            self.isIsolatedBottomIndicatorBlink = isIsolatedBottomIndicatorBlink
        }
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
        gridWidth: Int = 32,
        gridHeight: Int = 32,
        fullFrameThreshold: Double = 3.2,
        roiThreshold: Double = 2.4,
        localizedCellDeltaThreshold: UInt8 = 10,
        minLocalizedChangedCells: Int = 6,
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

    /// Returns true only when a genuine full-screen scene switch occurred between `previous` and `current`
    /// (both high global mean delta AND a majority of grid cells changed), so localized moving sky/clouds
    /// never unlock a static dialogue box while screen transitions (e.g. keyboard -> overworld) always do.
    public static func hasMajorSceneShift(
        previous: Signature,
        current: Signature,
        meanThreshold: Double = 26.0,
        changedCellDelta: Int = 14,
        minChangedFraction: Double = 0.55
    ) -> Bool {
        let count = min(previous.grid.count, current.grid.count)
        guard count > 0 else { return true }
        var total = 0
        var changed = 0
        for index in 0..<count {
            let delta = abs(Int(current.grid[index]) - Int(previous.grid[index]))
            total += delta
            if delta >= changedCellDelta {
                changed += 1
            }
        }
        let mean = Double(total) / Double(count)
        let fraction = Double(changed) / Double(count)
        return mean >= meanThreshold && fraction >= minChangedFraction
    }

    /// Measures exact luma change strictly inside a single normalized ROI box (top-left coordinates).
    /// Used to keep pixel-identical dialogue boxes locked even when clouds, water, or sprites move
    /// elsewhere on screen, and to detect the exact instant dialogue text starts or stops scrolling.
    public static func measureROIChange(
        previous: Signature,
        current: Signature,
        normalizedBox: CGRect,
        cellDeltaThreshold: UInt8 = 10
    ) -> ROIChange {
        guard previous.gridWidth == current.gridWidth,
              previous.gridHeight == current.gridHeight,
              previous.grid.count == current.grid.count,
              !current.grid.isEmpty
        else {
            return ROIChange(meanDiff: 255.0, maxCellDiff: 255, changedCells: 1, sampleCount: 1)
        }

        let gw = current.gridWidth
        let gh = current.gridHeight
        let count = current.grid.count
        let clamped = normalizedBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0.001, clamped.height > 0.001 else {
            return ROIChange(meanDiff: 0, maxCellDiff: 0, changedCells: 0, sampleCount: 0)
        }

        let minX = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))

        let usePeaks = previous.peakGrid.count == count && current.peakGrid.count == count
        var totalDiff = 0
        var maxDelta: UInt8 = 0
        var changedCells = 0
        var interiorChangedCells = 0
        var samples = 0
        let spanY = maxY - minY + 1
        let spanX = maxX - minX + 1
        let centerMinX = minX + max(0, spanX / 4)
        let centerMaxX = maxX - max(0, spanX / 4)
        for gy in minY...maxY {
            let rowStart = gy * gw
            let isBottomRow = (spanY >= 3 && gy == maxY)
            for gx in minX...maxX {
                let idx = rowStart + gx
                guard idx < count else { continue }
                let meanDelta = abs(Int(current.grid[idx]) - Int(previous.grid[idx]))
                let delta: Int
                if usePeaks {
                    let peakDelta = abs(Int(current.peakGrid[idx]) - Int(previous.peakGrid[idx]))
                    delta = max(meanDelta, (peakDelta * 3) / 4)
                } else {
                    delta = meanDelta
                }
                totalDiff += delta
                if delta > Int(maxDelta) {
                    maxDelta = UInt8(clamping: delta)
                }
                if delta >= Int(cellDeltaThreshold) {
                    changedCells += 1
                    let isBottomCenterCell = isBottomRow && gx >= centerMinX && gx <= centerMaxX
                    if !isBottomCenterCell {
                        interiorChangedCells += 1
                    }
                }
                samples += 1
            }
        }

        let mean = samples > 0 ? Double(totalDiff) / Double(samples) : 0.0
        let bottomBlinkOnly = samples >= 12
            && changedCells > 0
            && changedCells <= 3
            && interiorChangedCells == 0
        return ROIChange(
            meanDiff: mean,
            maxCellDiff: maxDelta,
            changedCells: changedCells,
            sampleCount: samples,
            isIsolatedBottomIndicatorBlink: bottomBlinkOnly
        )
    }

    /// Computes the tight normalized bounding box `[0, 1] x [0, 1]` enclosing all cells that changed
    /// between `previous` and `current` (using both mean luma and 3x3 peak luma so small crisp glyphs
    /// and menu cursors are always included). Returns `nil` when no cells exceed the thresholds.
    public static func changedBoundingBox(
        previous: Signature,
        current: Signature,
        cellDeltaThreshold: UInt8 = 10,
        peakDeltaThreshold: UInt8 = 44
    ) -> CGRect? {
        guard previous.gridWidth == current.gridWidth,
              previous.gridHeight == current.gridHeight,
              previous.grid.count == current.grid.count,
              !current.grid.isEmpty
        else {
            return nil
        }
        let gw = current.gridWidth
        let gh = current.gridHeight
        let count = current.grid.count
        let usePeaks = previous.peakGrid.count == count && current.peakGrid.count == count

        var minGX = gw
        var maxGX = -1
        var minGY = gh
        var maxGY = -1

        for gy in 0..<gh {
            let rowStart = gy * gw
            for gx in 0..<gw {
                let idx = rowStart + gx
                let meanDelta = abs(Int(current.grid[idx]) - Int(previous.grid[idx]))
                let peakDelta = usePeaks ? abs(Int(current.peakGrid[idx]) - Int(previous.peakGrid[idx])) : 0
                if meanDelta >= Int(cellDeltaThreshold) || peakDelta >= Int(peakDeltaThreshold) {
                    if gx < minGX { minGX = gx }
                    if gx > maxGX { maxGX = gx }
                    if gy < minGY { minGY = gy }
                    if gy > maxGY { maxGY = gy }
                }
            }
        }

        guard maxGX >= minGX, maxGY >= minGY else { return nil }
        let x = CGFloat(minGX) / CGFloat(gw)
        let y = CGFloat(minGY) / CGFloat(gh)
        let w = CGFloat(maxGX - minGX + 1) / CGFloat(gw)
        let h = CGFloat(maxGY - minGY + 1) / CGFloat(gh)
        return CGRect(x: x, y: y, width: w, height: h)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Returns true when pixels strictly inside `normalizedBox` changed meaningfully between two signatures.
    public static func hasROIChanged(
        previous: Signature,
        current: Signature,
        normalizedBox: CGRect,
        meanThreshold: Double = 2.6,
        cellDeltaThreshold: UInt8 = 10,
        minChangedCells: Int = 2
    ) -> Bool {
        let change = measureROIChange(
            previous: previous,
            current: current,
            normalizedBox: normalizedBox,
            cellDeltaThreshold: cellDeltaThreshold
        )
        guard change.sampleCount > 0 else { return false }
        if change.meanDiff >= meanThreshold {
            return true
        }
        if change.sampleCount <= 4 {
            return change.maxCellDiff >= max(cellDeltaThreshold + 4, 14)
        }
        return change.changedCells >= max(1, minChangedCells)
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

        let usePeaksGlobal = previous.peakGrid.count == count && current.peakGrid.count == count
        var totalDiff = 0
        var changedCells = 0
        var peakChangedCells = 0
        for index in 0..<count {
            let delta = abs(Int(current.grid[index]) - Int(previous.grid[index]))
            totalDiff += delta
            if delta >= Int(localizedCellDeltaThreshold) {
                changedCells += 1
            }
            if usePeaksGlobal {
                let peakDelta = abs(Int(current.peakGrid[index]) - Int(previous.peakGrid[index]))
                if peakDelta >= 48 {
                    peakChangedCells += 1
                }
            }
        }

        let meanFullDiff = Double(totalDiff) / Double(count)
        if meanFullDiff >= fullFrameThreshold
            || changedCells >= minLocalizedChangedCells
            || peakChangedCells >= 2
        {
            return true
        }

        if !activeNormalizedROIs.isEmpty {
            let usePeaks = previous.peakGrid.count == count && current.peakGrid.count == count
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
                            let meanDelta = abs(Int(current.grid[idx]) - Int(previous.grid[idx]))
                            let delta = usePeaks
                                ? max(meanDelta, (abs(Int(current.peakGrid[idx]) - Int(previous.peakGrid[idx])) * 3) / 4)
                                : meanDelta
                            roiDiff += delta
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
    /// Always outputs top-left display coordinates (accounting for OpenGL `verticallyFlipped` buffers).
    public func signature(from pixelBuffer: CVPixelBuffer, verticallyFlipped: Bool = false) -> Signature? {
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
        let cellCount = gridWidth * gridHeight
        var grid = [UInt8](repeating: 0, count: cellCount)
        var peakGrid = [UInt8](repeating: 0, count: cellCount)

        @inline(__always)
        func sampleLuma(at offset: Int) -> Int {
            let b = Int(ptr[offset])
            let g = Int(ptr[offset + 1])
            let r = Int(ptr[offset + 2])
            return (r * 77 + g * 150 + b * 29) >> 8
        }

        // 3x3 sub-sampling per grid cell (mean + peak luma, zero heap allocations in inner loop)
        // guarantees thin bright text strokes on dark backgrounds are never missed between single samples.
        for gy in 0..<gridHeight {
            let y0 = (gy * height) / gridHeight
            let y1 = max(y0 + 1, ((gy + 1) * height) / gridHeight)
            let spanY = max(1, y1 - y0)
            let r0 = min(height - 1, y0 + spanY / 6)
            let r1 = min(height - 1, y0 + spanY / 2)
            let r2 = min(height - 1, y0 + (spanY * 5) / 6)
            let py0 = (verticallyFlipped ? (height - 1 - r0) : r0) * bytesPerRow
            let py1 = (verticallyFlipped ? (height - 1 - r1) : r1) * bytesPerRow
            let py2 = (verticallyFlipped ? (height - 1 - r2) : r2) * bytesPerRow

            for gx in 0..<gridWidth {
                let x0 = (gx * width) / gridWidth
                let x1 = max(x0 + 1, ((gx + 1) * width) / gridWidth)
                let spanX = max(1, x1 - x0)
                let px0 = min(width - 1, x0 + spanX / 6) * 4
                let px1 = min(width - 1, x0 + spanX / 2) * 4
                let px2 = min(width - 1, x0 + (spanX * 5) / 6) * 4

                let l0 = sampleLuma(at: py0 + px0)
                let l1 = sampleLuma(at: py0 + px1)
                let l2 = sampleLuma(at: py0 + px2)
                let l3 = sampleLuma(at: py1 + px0)
                let l4 = sampleLuma(at: py1 + px1)
                let l5 = sampleLuma(at: py1 + px2)
                let l6 = sampleLuma(at: py2 + px0)
                let l7 = sampleLuma(at: py2 + px1)
                let l8 = sampleLuma(at: py2 + px2)

                let sum = l0 + l1 + l2 + l3 + l4 + l5 + l6 + l7 + l8
                let peak = max(max(max(l0, l1), max(l2, l3)), max(max(l4, l5), max(max(l6, l7), l8)))
                let idx = gy * gridWidth + gx
                grid[idx] = UInt8(clamping: sum / 9)
                peakGrid[idx] = UInt8(clamping: peak)
            }
        }
        return Signature(grid: grid, peakGrid: peakGrid, gridWidth: gridWidth, gridHeight: gridHeight)
    }

    /// Computes a compact luma signature (mean + peak per cell) by drawing a `CGImage` into a
    /// `3×` grayscale staging grid and pooling each 3×3 cell block.
    /// Always outputs top-left display coordinates (accounting for OpenGL `verticallyFlipped` buffers).
    public func signature(from cgImage: CGImage, verticallyFlipped: Bool = false) -> Signature? {
        let sub = 3
        let fineW = gridWidth * sub
        let fineH = gridHeight * sub
        var fine = [UInt8](repeating: 0, count: fineW * fineH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let rendered = fine.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress,
                  let context = CGContext(
                      data: base,
                      width: fineW,
                      height: fineH,
                      bitsPerComponent: 8,
                      bytesPerRow: fineW,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }
            context.interpolationQuality = .low
            if verticallyFlipped {
                context.translateBy(x: 0, y: CGFloat(fineH))
                context.scaleBy(x: 1, y: -1)
            }
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: fineW, height: fineH))
            return true
        }
        guard rendered else { return nil }

        let cellCount = gridWidth * gridHeight
        var grid = [UInt8](repeating: 0, count: cellCount)
        var peakGrid = [UInt8](repeating: 0, count: cellCount)
        for gy in 0..<gridHeight {
            let baseY = gy * sub
            for gx in 0..<gridWidth {
                let baseX = gx * sub
                var sum = 0
                var peak: UInt8 = 0
                for dy in 0..<sub {
                    let row = (baseY + dy) * fineW + baseX
                    for dx in 0..<sub {
                        let v = fine[row + dx]
                        sum += Int(v)
                        if v > peak {
                            peak = v
                        }
                    }
                }
                let idx = gy * gridWidth + gx
                grid[idx] = UInt8(clamping: sum / (sub * sub))
                peakGrid[idx] = peak
            }
        }
        return Signature(grid: grid, peakGrid: peakGrid, gridWidth: gridWidth, gridHeight: gridHeight)
    }
}
