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
        /// Per-cell minimum luma (min over 3x3 sub-samples) capturing crisp thin dark glyphs over bright
        /// or pastel dialogue boxes (e.g. black ink on cream/yellow/white panels).
        public let minGrid: [UInt8]
        public let gridWidth: Int
        public let gridHeight: Int

        public init(
            grid: [UInt8],
            peakGrid: [UInt8] = [],
            minGrid: [UInt8] = [],
            gridWidth: Int,
            gridHeight: Int
        ) {
            self.grid = grid
            self.peakGrid = peakGrid
            self.minGrid = minGrid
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

        /// True when the entire frame has collapsed into a flat low-contrast fade (intermediate fade-to-black
        /// before hitting `luma <= 14`, or white/grey screen transition) with no legible text contrast anywhere.
        public var isLowContrastTransition: Bool {
            guard !grid.isEmpty else { return false }
            let usePeaks = peakGrid.count == grid.count
            let useMins = minGrid.count == grid.count
            var globalMax: UInt8 = 0
            var globalMin: UInt8 = 255
            for idx in 0..<grid.count {
                let hi = usePeaks ? peakGrid[idx] : grid[idx]
                let lo = useMins ? minGrid[idx] : grid[idx]
                if hi > globalMax { globalMax = hi }
                if lo < globalMin { globalMin = lo }
            }
            return (Int(globalMax) - Int(globalMin)) <= 36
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

    /// Dark-ink stability measurement strictly anchored on `minGrid` for translucent/light dialogue
    /// panels (dark ink on bright/pastel animated backdrops such as Harvest Moon GBA).
    public struct DarkInkChange: Sendable, Equatable {
        public let inkMeanDiff: Double
        public let inkChangedCells: Int
        public let inkSampleCount: Int
        public let prevInkCells: Int
        public let currInkCells: Int
        /// True when a light dialogue box that previously contained dark ink lost nearly all ink
        /// (e.g. dismissed back to bright grass/sky).
        public let inkVanished: Bool
        /// True when a bright/pastel dialogue panel vanished over a dark backdrop (e.g. closed indoors/at night).
        public let backdropVanished: Bool

        public var inkChangedFraction: Double {
            guard inkSampleCount > 0 else { return 0.0 }
            return Double(inkChangedCells) / Double(inkSampleCount)
        }

        public init(
            inkMeanDiff: Double,
            inkChangedCells: Int,
            inkSampleCount: Int,
            prevInkCells: Int,
            currInkCells: Int,
            inkVanished: Bool,
            backdropVanished: Bool
        ) {
            self.inkMeanDiff = inkMeanDiff
            self.inkChangedCells = inkChangedCells
            self.inkSampleCount = inkSampleCount
            self.prevInkCells = prevInkCells
            self.currInkCells = currInkCells
            self.inkVanished = inkVanished
            self.backdropVanished = backdropVanished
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

    /// Detects a full menu/layout switch between two dark-background screens (e.g. Option -> Language,
    /// Dialogue -> Keyboard) using per-cell peak luma deltas where global mean luma stays below `sceneCutThreshold`.
    public static func hasDarkToDarkLayoutShift(
        previous: Signature,
        current: Signature,
        peakCellDelta: Int = 40,
        minPeakChangedFraction: Double = 0.34,
        minMeanPeakDiff: Double = 18.0
    ) -> Bool {
        let count = min(previous.grid.count, current.grid.count)
        guard count > 0 else { return false }

        var prevDarkCells = 0
        var curDarkCells = 0
        var totalMeanDelta = 0
        var meanChangedCells = 0
        for index in 0..<count {
            let p = Int(previous.grid[index])
            let c = Int(current.grid[index])
            if p <= 55 { prevDarkCells += 1 }
            if c <= 55 { curDarkCells += 1 }
            let delta = abs(c - p)
            totalMeanDelta += delta
            if delta >= 12 {
                meanChangedCells += 1
            }
        }
        // Only treat as a dark-to-dark menu/screen shift when both frames are predominantly dark;
        // bright sky/overworld water with scrolling clouds will stay false here.
        let bothPredominantlyDark = Double(prevDarkCells) / Double(count) >= 0.50
            && Double(curDarkCells) / Double(count) >= 0.50
        guard bothPredominantlyDark else { return false }

        let meanDiff = Double(totalMeanDelta) / Double(count)
        let meanChangedFraction = Double(meanChangedCells) / Double(count)
        if meanDiff >= 14.0 && meanChangedFraction >= 0.42 {
            return true
        }

        guard previous.peakGrid.count == count, current.peakGrid.count == count else {
            return false
        }
        var peakChangedCells = 0
        var totalPeakDelta = 0
        var activeCells = 0
        var replacedCells = 0
        for index in 0..<count {
            let prevPeak = Int(previous.peakGrid[index])
            let curPeak = Int(current.peakGrid[index])
            let pDelta = abs(curPeak - prevPeak)
            totalPeakDelta += pDelta
            if pDelta >= peakCellDelta {
                peakChangedCells += 1
            }
            if prevPeak >= 55 || curPeak >= 55 {
                activeCells += 1
                if (prevPeak >= 75 && curPeak <= 38) || (curPeak >= 75 && prevPeak <= 38) {
                    replacedCells += 1
                }
            }
        }
        let peakFraction = Double(peakChangedCells) / Double(count)
        let meanPeakDiff = Double(totalPeakDelta) / Double(count)
        if peakFraction >= minPeakChangedFraction && meanPeakDiff >= minMeanPeakDiff {
            return true
        }
        if activeCells >= max(16, count / 16) && Double(replacedCells) / Double(activeCells) >= 0.65 {
            return true
        }
        return false
    }

    /// Returns true only when a genuine full-screen scene switch occurred between `previous` and `current`
    /// (both high global mean delta AND a majority of grid cells changed, OR a dark-to-dark layout shift),
    /// so localized moving sky/clouds never unlock a static dialogue box while screen transitions always do.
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
        return (mean >= meanThreshold && fraction >= minChangedFraction)
            || hasDarkToDarkLayoutShift(previous: previous, current: current)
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
        let useMins = previous.minGrid.count == count && current.minGrid.count == count
        var totalDiff = 0
        var maxDelta: UInt8 = 0
        var changedCells = 0
        var interiorChangedCells = 0
        var changedMinX = gw
        var changedMaxX = -1
        var changedMinY = gh
        var changedMaxY = -1
        var samples = 0
        let spanY = maxY - minY + 1
        let spanX = maxX - minX + 1
        var boxHasDarkInterior = false
        if spanX >= 6 && spanY >= 4 {
            var darkInnerCount = 0
            var innerCount = 0
            for gy in (minY + 1)..<maxY {
                let rowStart = gy * gw
                for gx in (minX + 1)..<maxX {
                    let idx = rowStart + gx
                    guard idx < count else { continue }
                    innerCount += 1
                    if previous.grid[idx] <= 65 || current.grid[idx] <= 65 {
                        darkInnerCount += 1
                    }
                }
            }
            boxHasDarkInterior = innerCount > 0 && darkInnerCount * 100 >= innerCount * 35
        }
        let centerMinX = minX + max(0, spanX / 4)
        let centerMaxX = maxX - max(0, spanX / 4)
        // On a 32x32 luma grid, a tall dialogue box spans 6..13 rows and its blinking `▼` advance
        // indicator sits 1-2 cells above the decorative bottom frame (and 1-2 cells inside the right
        // border for JRPG bottom-right cursors), spanning up to 2x2..2x3 cells across grid boundaries.
        let bottomRowSlack = spanY >= 6 ? 2 : (spanY >= 4 ? 1 : 0)
        let rightCornerMinX = maxX - min(3, max(2, spanX / 8))
        for gy in minY...maxY {
            let rowStart = gy * gw
            let isBottomRow = spanY >= 2 && gy >= maxY - bottomRowSlack
            for gx in minX...maxX {
                let idx = rowStart + gx
                guard idx < count else { continue }
                let isOuterEdge = boxHasDarkInterior && (gy == minY || gx == minX || gx == maxX)
                if isOuterEdge && previous.grid[idx] >= 85 && current.grid[idx] >= 85 {
                    continue
                }
                let meanDelta = abs(Int(current.grid[idx]) - Int(previous.grid[idx]))
                var delta = meanDelta
                if usePeaks {
                    let peakDelta = abs(Int(current.peakGrid[idx]) - Int(previous.peakGrid[idx]))
                    delta = max(delta, (peakDelta * 3) / 4)
                }
                if useMins {
                    let prevMin = previous.minGrid[idx]
                    let curMin = current.minGrid[idx]
                    if min(prevMin, curMin) <= 105 && max(previous.grid[idx], current.grid[idx]) >= 140 {
                        let minDelta = abs(Int(curMin) - Int(prevMin))
                        delta = max(delta, (minDelta * 3) / 4)
                    }
                }
                totalDiff += delta
                if delta > Int(maxDelta) {
                    maxDelta = UInt8(clamping: delta)
                }
                if delta >= Int(cellDeltaThreshold) {
                    changedCells += 1
                    if gx < changedMinX { changedMinX = gx }
                    if gx > changedMaxX { changedMaxX = gx }
                    if gy < changedMinY { changedMinY = gy }
                    if gy > changedMaxY { changedMaxY = gy }
                    // Ignore isolated blinking RPG advance cursors (`▼`) at bottom-center (ActRaiser, Zelda)
                    // OR bottom-right corner (Final Fantasy, Pokémon, Dragon Quest).
                    let isBottomCenterCell = isBottomRow && gx >= centerMinX && gx <= centerMaxX
                    let isBottomRightCell = isBottomRow && spanX >= 6 && gx >= rightCornerMinX
                    if !isBottomCenterCell && !isBottomRightCell {
                        interiorChangedCells += 1
                    }
                }
                samples += 1
            }
        }

        let mean = samples > 0 ? Double(totalDiff) / Double(samples) : 0.0
        let maxBlinkCells = spanY >= 6 ? 6 : (spanY >= 4 ? 4 : 3)
        let changedSpanX = changedMaxX >= changedMinX ? (changedMaxX - changedMinX + 1) : 0
        let changedSpanY = changedMaxY >= changedMinY ? (changedMaxY - changedMinY + 1) : 0
        let isCompactLowerClusterBlink = samples >= 12
            && spanY >= 4
            && changedCells > 0
            && changedCells <= 4
            && changedSpanX <= 3
            && changedSpanY <= 2
            && (changedCells * 8 <= samples)
            && changedMinY >= minY + spanY / 2
            && ((changedMinX >= centerMinX && changedMaxX <= centerMaxX)
                || (spanX >= 6 && changedMinX >= rightCornerMinX))
        let bottomBlinkOnly = samples >= 8
            && changedCells > 0
            && ((changedCells <= maxBlinkCells
                && (changedCells <= 3 || changedCells * 8 <= samples)
                && interiorChangedCells == 0)
                || isCompactLowerClusterBlink)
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
        let useMins = previous.minGrid.count == count && current.minGrid.count == count
        let minInkThreshold = max(Int(peakDeltaThreshold), 48)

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
                let minInkDelta: Int
                if useMins {
                    let prevMin = previous.minGrid[idx]
                    let curMin = current.minGrid[idx]
                    if min(prevMin, curMin) <= 105 && max(previous.grid[idx], current.grid[idx]) >= 140 {
                        minInkDelta = abs(Int(curMin) - Int(prevMin))
                    } else {
                        minInkDelta = 0
                    }
                } else {
                    minInkDelta = 0
                }
                if meanDelta >= Int(cellDeltaThreshold)
                    || peakDelta >= Int(peakDeltaThreshold)
                    || minInkDelta >= minInkThreshold
                {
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

    private static func isHighContrastTextRange(
        _ luma: (minLuma: UInt8, maxPeak: UInt8),
        box: CGRect,
        in signature: Signature
    ) -> Bool {
        if luma.minLuma <= 42 && (Int(luma.maxPeak) - Int(luma.minLuma)) >= 140 {
            return true
        }
        guard luma.maxPeak >= 175
            && luma.minLuma <= 96
            && (Int(luma.maxPeak) - Int(luma.minLuma)) >= 115
        else {
            return false
        }
        let gw = signature.gridWidth
        let gh = signature.gridHeight
        let count = signature.grid.count
        guard gw > 0, gh > 0, count == gw * gh else { return false }
        let clamped = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull else { return false }
        let minX = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))
        var lightCells = 0
        var totalCells = 0
        for gy in minY...maxY {
            let rowStart = gy * gw
            for gx in minX...maxX {
                totalCells += 1
                if signature.grid[rowStart + gx] >= 150 {
                    lightCells += 1
                }
            }
        }
        return totalCells > 0 && lightCells * 100 >= totalCells * 45
    }

    /// Detects a newly appeared localized high-contrast text/dialogue window (both bright glyphs on
    /// dark boxes AND dark ink on bright/pastel/translucent panels) even when background sky, clouds,
    /// sprites, or 3D scenery are scrolling simultaneously elsewhere on screen.
    public static func changedHighContrastTextRegion(
        previous: Signature,
        current: Signature,
        cellDeltaThreshold: UInt8 = 10
    ) -> CGRect? {
        if let globalDirty = changedBoundingBox(
            previous: previous,
            current: current,
            cellDeltaThreshold: cellDeltaThreshold
        ) {
            let area = globalDirty.width * globalDirty.height
            if globalDirty.width >= 0.12
                && globalDirty.height >= 0.04
                && globalDirty.height <= 0.52
                && area <= 0.48
            {
                let luma = roiLumaRange(in: current, normalizedBox: globalDirty)
                if isHighContrastTextRange(luma, box: globalDirty, in: current) {
                    return globalDirty
                }
            } else if globalDirty.width >= 0.025
                && globalDirty.width < 0.12
                && globalDirty.height >= 0.025
                && globalDirty.height <= 0.30
            {
                let luma = roiLumaRange(in: current, normalizedBox: globalDirty)
                if isHighContrastTextRange(luma, box: globalDirty, in: current) {
                    let expandedPanel = expandDarkDialoguePanelBounds(
                        in: current,
                        from: globalDirty,
                        maxExtraHeight: 0.22
                    )
                    if expandedPanel.width >= 0.25 {
                        return expandedPanel
                    }
                }
            }
        }

        // Fallback when moving clouds/water/sprites expand `globalDirty` beyond a single box:
        // isolate contiguous vertical bands separately for dark dialogue panels and bright/pastel
        // dialogue panels so foreground scenery never merges with an opening dialogue window.
        let gw = current.gridWidth
        let gh = current.gridHeight
        let count = current.grid.count
        guard gw > 0, gh > 0, count > 0,
              previous.gridWidth == gw,
              previous.gridHeight == gh,
              previous.grid.count == count else {
            return nil
        }
        let usePeaks = previous.peakGrid.count == count && current.peakGrid.count == count
        let useMins = previous.minGrid.count == count && current.minGrid.count == count
        var darkRowCount = Array(repeating: 0, count: gh)
        var darkRowMinX = Array(repeating: gw, count: gh)
        var darkRowMaxX = Array(repeating: -1, count: gh)
        var lightRowCount = Array(repeating: 0, count: gh)
        var lightRowMinX = Array(repeating: gw, count: gh)
        var lightRowMaxX = Array(repeating: -1, count: gh)
        for gy in 0..<gh {
            let rowStart = gy * gw
            for gx in 0..<gw {
                let idx = rowStart + gx
                let curMean = current.grid[idx]
                let prevMean = previous.grid[idx]
                var delta = abs(Int(curMean) - Int(prevMean))
                let curPeak = usePeaks ? current.peakGrid[idx] : curMean
                if usePeaks {
                    let peakDelta = abs(Int(curPeak) - Int(previous.peakGrid[idx]))
                    if peakDelta >= 22 {
                        delta = max(delta, peakDelta / 2)
                    }
                }
                let curMin = useMins ? current.minGrid[idx] : curMean
                let prevMin = useMins ? previous.minGrid[idx] : prevMean
                if useMins && min(curMin, prevMin) <= 105 && max(curMean, prevMean) >= 140 {
                    let minDelta = abs(Int(curMin) - Int(prevMin))
                    if minDelta >= 22 {
                        delta = max(delta, minDelta / 2)
                    }
                }
                guard delta >= Int(cellDeltaThreshold) else { continue }
                let isDarkPanelCell = curMean <= 48 || (curMean <= 72 && curPeak >= 180)
                if isDarkPanelCell {
                    darkRowCount[gy] += 1
                    if gx < darkRowMinX[gy] { darkRowMinX[gy] = gx }
                    if gx > darkRowMaxX[gy] { darkRowMaxX[gy] = gx }
                }
                let isLightPanelCell = curMean >= 155
                    && (curMin <= 96 || prevMin <= 96 || abs(Int(curMean) - Int(prevMean)) >= 28)
                if isLightPanelCell {
                    lightRowCount[gy] += 1
                    if gx < lightRowMinX[gy] { lightRowMinX[gy] = gx }
                    if gx > lightRowMaxX[gy] { lightRowMaxX[gy] = gx }
                }
            }
        }

        var bestHits = 0
        var bestBox: CGRect?
        func scanBands(rowCount: [Int], rowMinX: [Int], rowMaxX: [Int]) {
            var gy = 0
            while gy < gh {
                if rowCount[gy] < 3 {
                    gy += 1
                    continue
                }
                let startY = gy
                var endY = gy
                var bandHits = 0
                var minX = gw
                var maxX = -1
                while gy < gh && rowCount[gy] >= 3 {
                    endY = gy
                    bandHits += rowCount[gy]
                    if rowMinX[gy] < minX { minX = rowMinX[gy] }
                    if rowMaxX[gy] > maxX { maxX = rowMaxX[gy] }
                    gy += 1
                }
                guard bandHits >= 4, maxX >= minX else { continue }
                let box = CGRect(
                    x: CGFloat(minX) / CGFloat(gw),
                    y: CGFloat(startY) / CGFloat(gh),
                    width: CGFloat(maxX - minX + 1) / CGFloat(gw),
                    height: CGFloat(endY - startY + 1) / CGFloat(gh)
                ).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                let area = box.width * box.height
                guard box.width >= 0.12,
                      box.height >= 0.03,
                      box.height <= 0.52,
                      area <= 0.48 else {
                    continue
                }
                let luma = roiLumaRange(in: current, normalizedBox: box)
                guard isHighContrastTextRange(luma, box: box, in: current) else {
                    continue
                }
                if bandHits > bestHits {
                    bestHits = bandHits
                    bestBox = box
                }
            }
        }
        scanBands(rowCount: darkRowCount, rowMinX: darkRowMinX, rowMaxX: darkRowMaxX)
        scanBands(rowCount: lightRowCount, rowMinX: lightRowMinX, rowMaxX: lightRowMaxX)
        return bestBox
    }

    /// Expands an initial dialogue/menu region downward (and rightward on partial light panels)
    /// strictly across contiguous dialogue panel rows/columns while stopping immediately at surrounding
    /// gameplay sky/clouds/terrain so scrolling scenery never keeps settle waiting.
    public static func expandDarkDialoguePanelBounds(
        in signature: Signature,
        from initialBox: CGRect,
        maxExtraHeight: CGFloat = 0.22
    ) -> CGRect {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let base = initialBox.intersection(unit)
        guard !base.isNull, base.width > 0.001, base.height > 0.001 else {
            return initialBox
        }
        let gw = signature.gridWidth
        let gh = signature.gridHeight
        let count = signature.grid.count
        guard gw > 0, gh > 0, count == gw * gh else {
            return base
        }

        let usePeaks = signature.peakGrid.count == count
        let minX = max(0, min(gw - 1, Int(floor(base.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(base.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(base.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(base.maxY * CGFloat(gh))) - 1))
        let rowSpan = max(1, maxX - minX + 1)
        let extraRows = max(0, Int(ceil(maxExtraHeight * CGFloat(gh))))

        var darkSeedCells = 0
        var lightSeedCells = 0
        var totalSeedCells = 0
        for gy in minY...maxY {
            let rowStart = gy * gw
            for gx in minX...maxX {
                let idx = rowStart + gx
                let curMean = signature.grid[idx]
                let curPeak = usePeaks ? signature.peakGrid[idx] : curMean
                totalSeedCells += 1
                if curMean <= 52 || (curMean <= 76 && curPeak >= 180) {
                    darkSeedCells += 1
                }
                if curMean >= 150 {
                    lightSeedCells += 1
                }
            }
        }
        let isLightPanel = totalSeedCells > 0
            && darkSeedCells * 100 < totalSeedCells * 45
            && lightSeedCells * 100 >= totalSeedCells * 55

        if isLightPanel {
            func isLightPanelRow(_ gy: Int, minLightPercent: Int) -> Bool {
                guard gy >= 0, gy < gh else { return false }
                let rowStart = gy * gw
                var lightCells = 0
                for gx in minX...maxX {
                    if signature.grid[rowStart + gx] >= 150 {
                        lightCells += 1
                    }
                }
                return lightCells * 100 >= rowSpan * minLightPercent
            }

            var expandedMinY = minY
            if expandedMinY > 0 && isLightPanelRow(expandedMinY - 1, minLightPercent: 65) {
                expandedMinY -= 1
            }
            var expandedMaxY = maxY
            if extraRows > 0 && expandedMaxY + 1 < gh {
                let limitY = min(gh - 1, expandedMaxY + extraRows)
                for gy in (expandedMaxY + 1)...limitY {
                    if isLightPanelRow(gy, minLightPercent: 55) {
                        expandedMaxY = gy
                    } else {
                        break
                    }
                }
            }

            var expandedMaxX = maxX
            if base.width < 0.72 && expandedMaxX + 1 < gw {
                let colSpan = max(1, expandedMaxY - expandedMinY + 1)
                func isLightPanelCol(_ gx: Int, minLightPercent: Int) -> Bool {
                    var lightCells = 0
                    for gy in expandedMinY...expandedMaxY {
                        if signature.grid[gy * gw + gx] >= 150 {
                            lightCells += 1
                        }
                    }
                    return lightCells * 100 >= colSpan * minLightPercent
                }
                for gx in (expandedMaxX + 1)..<gw {
                    if isLightPanelCol(gx, minLightPercent: 55) {
                        expandedMaxX = gx
                    } else {
                        break
                    }
                }
            }

            let panelRect = CGRect(
                x: CGFloat(minX) / CGFloat(gw),
                y: CGFloat(expandedMinY) / CGFloat(gh),
                width: CGFloat(expandedMaxX - minX + 1) / CGFloat(gw),
                height: CGFloat(expandedMaxY - expandedMinY + 1) / CGFloat(gh)
            ).intersection(unit)
            return panelRect.isNull ? base : base.union(panelRect).intersection(unit)
        }

        func isDarkPanelRow(_ gy: Int, minDarkPercent: Int) -> Bool {
            guard gy >= 0, gy < gh else { return false }
            let rowStart = gy * gw
            var darkCells = 0
            for gx in minX...maxX {
                let idx = rowStart + gx
                let curMean = signature.grid[idx]
                let curPeak = usePeaks ? signature.peakGrid[idx] : curMean
                if curMean <= 52 || (curMean <= 76 && curPeak >= 180) {
                    darkCells += 1
                }
            }
            return darkCells * 100 >= rowSpan * minDarkPercent
        }

        var expandedMinY = minY
        if expandedMinY > 0 && isDarkPanelRow(expandedMinY - 1, minDarkPercent: 65) {
            expandedMinY -= 1
        }
        var expandedMaxY = maxY
        if extraRows > 0 && expandedMaxY + 1 < gh {
            let limitY = min(gh - 1, expandedMaxY + extraRows)
            for gy in (expandedMaxY + 1)...limitY {
                if isDarkPanelRow(gy, minDarkPercent: 55) {
                    expandedMaxY = gy
                } else {
                    break
                }
            }
        }

        let panelRect = CGRect(
            x: CGFloat(minX) / CGFloat(gw),
            y: CGFloat(expandedMinY) / CGFloat(gh),
            width: CGFloat(maxX - minX + 1) / CGFloat(gw),
            height: CGFloat(expandedMaxY - expandedMinY + 1) / CGFloat(gh)
        ).intersection(unit)
        return panelRect.isNull ? base : base.union(panelRect).intersection(unit)
    }

    /// Samples minimum luma (`minGrid` when present, falling back to `grid`) and maximum peak luma
    /// inside `normalizedBox` so callers detect high contrast for both bright-on-dark and dark-on-light boxes.
    public static func roiLumaRange(
        in signature: Signature,
        normalizedBox: CGRect
    ) -> (minLuma: UInt8, maxPeak: UInt8) {
        let gw = signature.gridWidth
        let gh = signature.gridHeight
        let count = signature.grid.count
        guard gw > 0, gh > 0, count > 0 else { return (255, 0) }
        let clamped = normalizedBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0.001, clamped.height > 0.001 else { return (255, 0) }

        let minX = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))
        let usePeaks = signature.peakGrid.count == count
        let useMins = signature.minGrid.count == count

        var minVal: UInt8 = 255
        var maxVal: UInt8 = 0
        for gy in minY...maxY {
            let rowStart = gy * gw
            for gx in minX...maxX {
                let idx = rowStart + gx
                guard idx < count else { continue }
                let mean = signature.grid[idx]
                let peak = usePeaks ? signature.peakGrid[idx] : mean
                let low = useMins ? signature.minGrid[idx] : mean
                if low < minVal { minVal = low }
                if peak > maxVal { maxVal = peak }
            }
        }
        return (minVal, maxVal)
    }

    /// Classifies the presentation panel family strictly inside `normalizedBox` using the
    /// already-computed luma signature grid (zero extra pixel readback):
    /// - `.opaqueDarkPanel`: dark/blue/black solid RPG dialogue panels (e.g. FF4, ActRaiser).
    /// - `.translucentLightPanel`: bright/pastel or semi-transparent dialogue boxes with dark ink
    ///   (e.g. Harvest Moon GBA) when `minGrid` sub-samples are populated.
    /// - `.floatingOverlayUI`: textured/3D floating menus or mixed-polarity labels.
    public static func classifyPanelKind(
        in signature: Signature,
        normalizedBox: CGRect
    ) -> RBTranslationPanelKind {
        let gw = signature.gridWidth
        let gh = signature.gridHeight
        let count = signature.grid.count
        guard gw > 0, gh > 0, count == gw * gh else { return .unknown }
        let clamped = normalizedBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0.001, clamped.height > 0.001 else { return .unknown }

        let minX = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))
        let useMins = signature.minGrid.count == count

        var darkCells = 0
        var lightCells = 0
        var darkInkCells = 0
        var minLuma: UInt8 = 255
        var samples = 0
        for gy in minY...maxY {
            let rowStart = gy * gw
            for gx in minX...maxX {
                let idx = rowStart + gx
                let mean = signature.grid[idx]
                let low = useMins ? signature.minGrid[idx] : mean
                if mean <= 72 { darkCells += 1 }
                if mean >= 150 { lightCells += 1 }
                if useMins && low <= 105 && mean >= 140 { darkInkCells += 1 }
                if low < minLuma { minLuma = low }
                samples += 1
            }
        }
        guard samples > 0 else { return .unknown }
        if darkCells * 100 >= samples * 50 {
            return .opaqueDarkPanel
        }
        if useMins && lightCells * 100 >= samples * 50 && (darkInkCells >= 2 || minLuma <= 96) {
            return .translucentLightPanel
        }
        return .floatingOverlayUI
    }

    /// Measures dark-ink stroke changes inside a translucent/light dialogue panel strictly via
    /// clamped `minGrid` deltas so background sprites/grass moving behind a semi-transparent pastel
    /// box (luma 125..245) yield near-zero ink delta while real text changes or box dismissal fire cleanly.
    public static func measureDarkInkChange(
        previous: Signature,
        current: Signature,
        normalizedBox: CGRect,
        inkThreshold: UInt8 = 105,
        clampCeiling: Int = 120,
        cellDeltaThreshold: Int = 28
    ) -> DarkInkChange {
        let gw = current.gridWidth
        let gh = current.gridHeight
        let count = current.grid.count
        guard gw > 0, gh > 0,
              previous.gridWidth == gw,
              previous.gridHeight == gh,
              previous.grid.count == count,
              previous.minGrid.count == count,
              current.minGrid.count == count
        else {
            return DarkInkChange(
                inkMeanDiff: 255.0,
                inkChangedCells: 1,
                inkSampleCount: 1,
                prevInkCells: 0,
                currInkCells: 0,
                inkVanished: false,
                backdropVanished: false
            )
        }
        let clamped = normalizedBox.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clamped.isNull, clamped.width > 0.001, clamped.height > 0.001 else {
            return DarkInkChange(
                inkMeanDiff: 0.0,
                inkChangedCells: 0,
                inkSampleCount: 0,
                prevInkCells: 0,
                currInkCells: 0,
                inkVanished: false,
                backdropVanished: false
            )
        }

        let minX = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
        let maxX = max(minX, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
        let minY = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
        let maxY = max(minY, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))

        var samples = 0
        var prevLightCells = 0
        var currLightCells = 0
        var prevInkCells = 0
        var currInkCells = 0
        var inkSamples = 0
        var inkTotalDiff = 0
        var inkChangedCells = 0

        for gy in minY...maxY {
            let rowStart = gy * gw
            for gx in minX...maxX {
                let idx = rowStart + gx
                samples += 1
                if previous.grid[idx] >= 150 { prevLightCells += 1 }
                if current.grid[idx] >= 150 { currLightCells += 1 }
                let prevMin = previous.minGrid[idx]
                let currMin = current.minGrid[idx]
                let hadInk = prevMin <= inkThreshold
                let hasInk = currMin <= inkThreshold
                if hadInk { prevInkCells += 1 }
                if hasInk { currInkCells += 1 }
                if hadInk || hasInk {
                    let clampedPrev = min(Int(prevMin), clampCeiling)
                    let clampedCurr = min(Int(currMin), clampCeiling)
                    let delta = abs(clampedCurr - clampedPrev)
                    inkSamples += 1
                    inkTotalDiff += delta
                    if delta >= cellDeltaThreshold {
                        inkChangedCells += 1
                    }
                }
            }
        }

        let inkMean = inkSamples > 0 ? Double(inkTotalDiff) / Double(inkSamples) : 0.0
        let inkVanished = prevInkCells >= 3 && currInkCells <= 1
        let backdropVanished = samples > 0
            && (prevLightCells * 100 >= samples * 50)
            && (currLightCells * 100 < samples * 25)
        return DarkInkChange(
            inkMeanDiff: inkMean,
            inkChangedCells: inkChangedCells,
            inkSampleCount: inkSamples,
            prevInkCells: prevInkCells,
            currInkCells: currInkCells,
            inkVanished: inkVanished,
            backdropVanished: backdropVanished
        )
    }

    /// Evaluates whether a translucent light panel's dark ink meaningfully changed or disappeared
    /// under an isolated `RBTranslationPanelPolicy`.
    public static func hasDarkInkChanged(
        previous: Signature,
        current: Signature,
        normalizedBox: CGRect,
        policy: RBTranslationPanelPolicy = RBTranslationPanelPolicy.policy(for: .translucentLightPanel)
    ) -> Bool {
        let ink = measureDarkInkChange(
            previous: previous,
            current: current,
            normalizedBox: normalizedBox
        )
        if ink.inkVanished || ink.backdropVanished {
            return true
        }
        guard ink.inkSampleCount > 0 else { return false }
        if ink.inkMeanDiff >= policy.darkInkChangeMeanThreshold {
            return true
        }
        return ink.inkChangedCells >= policy.darkInkMinChangedCells
            && ink.inkChangedFraction >= policy.darkInkChangedCellRatioThreshold
    }

    /// Returns true when pixels strictly inside `normalizedBox` changed meaningfully between two signatures,
    /// automatically ignoring isolated bottom-center/bottom-right blinking RPG prompt arrows (`▼`).
    public static func hasROIChanged(
        previous: Signature,
        current: Signature,
        normalizedBox: CGRect,
        meanThreshold: Double = 2.6,
        cellDeltaThreshold: UInt8 = 10,
        minChangedCells: Int = 2,
        ignoreBottomIndicatorBlink: Bool = true
    ) -> Bool {
        let change = measureROIChange(
            previous: previous,
            current: current,
            normalizedBox: normalizedBox,
            cellDeltaThreshold: cellDeltaThreshold
        )
        guard change.sampleCount > 0 else { return false }
        if ignoreBottomIndicatorBlink && change.isIsolatedBottomIndicatorBlink {
            return false
        }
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
        let useMinsGlobal = previous.minGrid.count == count && current.minGrid.count == count
        var totalDiff = 0
        var changedCells = 0
        var peakChangedCells = 0
        var minInkChangedCells = 0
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
            if useMinsGlobal {
                let prevMin = previous.minGrid[index]
                let curMin = current.minGrid[index]
                if min(prevMin, curMin) <= 105 && max(previous.grid[index], current.grid[index]) >= 140 {
                    let minDelta = abs(Int(curMin) - Int(prevMin))
                    if minDelta >= 48 {
                        minInkChangedCells += 1
                    }
                }
            }
        }

        let meanFullDiff = Double(totalDiff) / Double(count)
        if meanFullDiff >= fullFrameThreshold
            || changedCells >= minLocalizedChangedCells
            || peakChangedCells >= 2
            || minInkChangedCells >= 2
        {
            return true
        }

        if !activeNormalizedROIs.isEmpty {
            let usePeaks = previous.peakGrid.count == count && current.peakGrid.count == count
            let useMins = previous.minGrid.count == count && current.minGrid.count == count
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
                            var delta = usePeaks
                                ? max(meanDelta, (abs(Int(current.peakGrid[idx]) - Int(previous.peakGrid[idx])) * 3) / 4)
                                : meanDelta
                            if useMins {
                                let prevMin = previous.minGrid[idx]
                                let curMin = current.minGrid[idx]
                                if min(prevMin, curMin) <= 105 && max(previous.grid[idx], current.grid[idx]) >= 140 {
                                    delta = max(delta, (abs(Int(curMin) - Int(prevMin)) * 3) / 4)
                                }
                            }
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
        var minGrid = [UInt8](repeating: 0, count: cellCount)

        @inline(__always)
        func sampleLuma(at offset: Int) -> Int {
            let b = Int(ptr[offset])
            let g = Int(ptr[offset + 1])
            let r = Int(ptr[offset + 2])
            return (r * 77 + g * 150 + b * 29) >> 8
        }

        // 3x3 sub-sampling per grid cell (mean + peak + min luma, zero heap allocations in inner loop)
        // guarantees thin bright text on dark boxes AND dark text on light boxes are never missed.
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
                let minVal = min(min(min(l0, l1), min(l2, l3)), min(min(l4, l5), min(min(l6, l7), l8)))
                let idx = gy * gridWidth + gx
                grid[idx] = UInt8(clamping: sum / 9)
                peakGrid[idx] = UInt8(clamping: peak)
                minGrid[idx] = UInt8(clamping: minVal)
            }
        }
        return Signature(grid: grid, peakGrid: peakGrid, minGrid: minGrid, gridWidth: gridWidth, gridHeight: gridHeight)
    }

    /// Computes a compact luma signature (mean + peak + min per cell) by drawing a `CGImage` into a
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
        var minGrid = [UInt8](repeating: 0, count: cellCount)
        for gy in 0..<gridHeight {
            let baseY = gy * sub
            for gx in 0..<gridWidth {
                let baseX = gx * sub
                var sum = 0
                var peak: UInt8 = 0
                var minVal: UInt8 = 255
                for dy in 0..<sub {
                    let row = (baseY + dy) * fineW + baseX
                    for dx in 0..<sub {
                        let v = fine[row + dx]
                        sum += Int(v)
                        if v > peak {
                            peak = v
                        }
                        if v < minVal {
                            minVal = v
                        }
                    }
                }
                let idx = gy * gridWidth + gx
                grid[idx] = UInt8(clamping: sum / (sub * sub))
                peakGrid[idx] = peak
                minGrid[idx] = minVal
            }
        }
        return Signature(grid: grid, peakGrid: peakGrid, minGrid: minGrid, gridWidth: gridWidth, gridHeight: gridHeight)
    }
}
