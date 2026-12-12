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
            minimumConfidence: 0.35,
            maxVerticalGapFactor: 1.40,
            maxHeightRatio: 2.25,
            minHorizontalOverlapOrMargin: 0.04,
            maxBlocksPerScreen: 14
        )

        public init(
            minimumConfidence: Float = 0.35,
            maxVerticalGapFactor: CGFloat = 1.40,
            maxHeightRatio: CGFloat = 2.25,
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

    private static let keyboardRowSignatures: [String] = [
        "qwert", "werty", "ertyu", "rtyui", "tyuio", "yuiop",
        "asdfg", "sdfgh", "dfghj", "fghjk", "ghjkl",
        "zxcvb", "xcvbn", "cvbnm",
        "azert", "zerty", "qsdfg", "wxcvb",
        "qwertz", "yxcvb",
    ]

    private static let virtualKeyboardControlKeys: Set<String> = [
        "bs", "ed", "end", "del", "ok", "sp", "spc", "clr", "esc",
        "back", "done", "caps", "shift", "space", "rub", "ep", "eo",
        "かな", "カナ", "英数", "消", "終", "決定", "もどる", "おわり",
    ]

    /// Detects on-screen virtual keyboards and character-entry grids (Latin A-Z/a-z, digits 0-9,
    /// QWERTY/AZERTY/QWERTZ layouts, Japanese Hiragana/Katakana Gojūon grids, Cyrillic/Hangul pickers)
    /// so RewindTranslation never translates or covers character-naming keyboards.
    public static func isVirtualKeyboardText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 5 else { return false }

        // 1. QWERTY / AZERTY / QWERTZ row signatures on compacted ASCII letters.
        var asciiLetters = ""
        asciiLetters.reserveCapacity(trimmed.count)
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v >= 0x41 && v <= 0x5A {
                asciiLetters.append(Character(UnicodeScalar(v + 32)!))
            } else if v >= 0x61 && v <= 0x7A {
                asciiLetters.append(Character(scalar))
            }
        }
        if asciiLetters.count >= 5 {
            for sig in keyboardRowSignatures where asciiLetters.contains(sig) {
                return true
            }
        }

        // 2. Monotonic codepoint runs (A B C D E..., N O P Q R..., a b c d e..., 0 1 2 3 4...,
        //    あ い う え お / ア イ ウ エ オ / Cyrillic / Hangul Jamo grids), tolerating single-key
        //    OCR skips caused by cursor arrows (▶, •) inside the grid.
        enum KeyFamily: Equatable {
            case latin
            case digit
            case hiragana
            case katakana
            case cyrillic
            case hangulJamo
        }

        var items: [(family: KeyFamily, code: UInt32)] = []
        items.reserveCapacity(trimmed.unicodeScalars.count)
        var kanjiCount = 0
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v >= 0x41 && v <= 0x5A {
                items.append((.latin, v + 32))
            } else if v >= 0x61 && v <= 0x7A {
                items.append((.latin, v))
            } else if v >= 0x30 && v <= 0x39 {
                items.append((.digit, v))
            } else if v >= 0x3041 && v <= 0x3096 {
                items.append((.hiragana, v))
            } else if v >= 0x30A1 && v <= 0x30F6 {
                items.append((.katakana, v))
            } else if v >= 0x0410 && v <= 0x042F {
                items.append((.cyrillic, v + 32))
            } else if v >= 0x0430 && v <= 0x044F {
                items.append((.cyrillic, v))
            } else if v >= 0x3131 && v <= 0x3163 {
                items.append((.hangulJamo, v))
            } else if (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) {
                kanjiCount += 1
            }
        }

        if items.count >= 5 {
            var longestRun = 1
            var currentRun = 1
            var longestKanaRun = 1
            var currentKanaRun = 1
            var ascendingSteps = 0

            for i in 1..<items.count {
                let prev = items[i - 1]
                let curr = items[i]
                if prev.family == curr.family, curr.code > prev.code {
                    let delta = curr.code - prev.code
                    let isKana = (curr.family == .hiragana || curr.family == .katakana)
                    let maxStep: UInt32 = isKana ? 3 : 2
                    if delta >= 1 && delta <= maxStep {
                        ascendingSteps += 1
                        if isKana {
                            currentKanaRun += 1
                            if currentKanaRun > longestKanaRun {
                                longestKanaRun = currentKanaRun
                            }
                            currentRun = 1
                        } else {
                            currentRun += 1
                            if currentRun > longestRun {
                                longestRun = currentRun
                            }
                            currentKanaRun = 1
                        }
                        continue
                    }
                }
                currentRun = 1
                currentKanaRun = 1
            }

            if longestRun >= 5 {
                return true
            }
            if longestKanaRun >= 5 && kanjiCount <= 2 {
                return true
            }
            let stepRatio = Double(ascendingSteps) / Double(items.count - 1)
            if items.count >= 10 && kanjiCount <= 2 && stepRatio >= 0.48 {
                return true
            }
        }

        // 3. Spaced single-character key grid (e.g. "A B C D E F G" or symbol/custom key rows).
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "•▶▷▸▪/|;"))
        let tokens = trimmed.components(separatedBy: separators).filter { !$0.isEmpty }
        if tokens.count >= 6 {
            let keyLikeCount = tokens.reduce(into: 0) { count, token in
                let stripped = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,'\""))
                let lower = stripped.lowercased()
                if stripped.count == 1 || virtualKeyboardControlKeys.contains(lower) {
                    count += 1
                }
            }
            if Double(keyLikeCount) / Double(tokens.count) >= 0.65 {
                return true
            }
        }

        return false
    }

    /// Detects lines dominated by OCR corruption artifacts (unmatched brackets glued to uppercase tokens,
    /// repeated HUD health/meter bars like `||||||||` / `IIIIIIII` / `--------`, or stray symbols/digits
    /// embedded inside Latin letters such as `Fer:ro"` or `oe00le`).
    public static func isLikelyOCRGibberish(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        // Repeated meter / bar / blank fill characters (4+ identical glyphs in a row).
        let meterGlyphs: Set<Character> = ["|", "I", "l", "-", "=", "_", "•", "/"]
        var runChar: Character?
        var runLen = 0
        for ch in trimmed {
            if meterGlyphs.contains(ch) {
                if ch == runChar {
                    runLen += 1
                    if runLen >= 4 {
                        return true
                    }
                } else {
                    runChar = ch
                    runLen = 1
                }
            } else {
                runChar = nil
                runLen = 0
            }
        }

        // Unmatched opening/closing bracket glued directly to uppercase HUD text (e.g. "[SIMOFILLMORE").
        if (trimmed.hasPrefix("[") && !trimmed.contains("]"))
            || (trimmed.hasPrefix("]") && !trimmed.contains("["))
        {
            let afterBracket = trimmed.dropFirst()
            if let first = afterBracket.first, first.isUppercase {
                return true
            }
        }

        // Check tokens for digits or stray punctuation strictly sandwiched between Latin letters
        // (e.g. "oe00le", "wi11", "Pekindv\"i"), while allowing normal game terms like "3DS", "PS2",
        // "Lv12", "1st", "R2D2", or "TIP:Hold".
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        var garbledTokens = 0
        let internalNoiseChars = CharacterSet(charactersIn: ";\"[]{}<>\\|")
        for tokenSub in tokens {
            let token = String(tokenSub).trimmingCharacters(in: CharacterSet(charactersIn: ".,!?'\"()"))
            guard token.count >= 4 else { continue }
            let scalars = Array(token.unicodeScalars)
            var hasInternalCorruption = false
            var idx = 1
            while idx < scalars.count - 1 {
                let curr = scalars[idx]
                // Detect single or multi-digit runs embedded strictly between Latin letters
                // where at least one side is lowercase (e.g. "oe00le", "ca11ed", "wi11"),
                // while preserving uppercase codes ("R2D2", "B2B") and prefixes/suffixes ("3DS", "PS2", "Lv12", "1st").
                if CharacterSet.decimalDigits.contains(curr) {
                    var end = idx
                    while end + 1 < scalars.count - 1 && CharacterSet.decimalDigits.contains(scalars[end + 1]) {
                        end += 1
                    }
                    let left = scalars[idx - 1]
                    let right = scalars[end + 1]
                    if isASCIILatin(left) && isASCIILatin(right),
                       isASCIILowercase(left) || isASCIILowercase(right)
                    {
                        hasInternalCorruption = true
                        break
                    }
                    idx = end + 1
                    continue
                }

                let prev = scalars[idx - 1]
                let next = scalars[idx + 1]
                if isASCIILatin(prev) && isASCIILatin(next) {
                    if internalNoiseChars.contains(curr) {
                        hasInternalCorruption = true
                        break
                    }
                    // Colon sandwiched strictly between two lowercase letters (e.g. "Fer:ro") is OCR noise,
                    // whereas "TIP:Hold" or "NAME:HERO" has an uppercase boundary.
                    if curr == ":", isASCIILowercase(prev) && isASCIILowercase(next) {
                        hasInternalCorruption = true
                        break
                    }
                }
                idx += 1
            }
            if hasInternalCorruption {
                garbledTokens += 1
            }
        }
        if garbledTokens >= 2 {
            return true
        }
        if tokens.count <= 2 && garbledTokens >= 1 {
            return true
        }
        return false
    }

    private static func isASCIILatin(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    private static func isASCIILowercase(_ scalar: UnicodeScalar) -> Bool {
        scalar.value >= 0x61 && scalar.value <= 0x7A
    }

    /// Filters non-translatable noise (pure punctuation, lone digits/HUD counters, virtual keyboards,
    /// HUD meter bars, or a single hallucinated CJK glyph glued to score digits such as `"泰98869888"`).
    public static func isMeaningfulGameText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if isVirtualKeyboardText(trimmed) { return false }
        if isLikelyOCRGibberish(trimmed) { return false }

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

    /// Groups recognized lines per screen into ordered, strictly non-overlapping `RBGroupedTextBlock`s.
    public static func group(lines: [RBRecognizedLine], options: Options = .default) -> [RBGroupedTextBlock] {
        let byScreenRaw = Dictionary(grouping: lines, by: \.screenIndex)
        var allBlocks: [RBGroupedTextBlock] = []

        for screenIndex in byScreenRaw.keys.sorted() {
            guard let rawScreenLines = byScreenRaw[screenIndex], !rawScreenLines.isEmpty else { continue }
            let screenOutputRect = rawScreenLines[0].screenOutputRect

            // Step 0: sort raw lines and detect virtual-keyboard regions on this screen BEFORE filtering
            // so character-entry grids AND the player's typed name slot above them are cleanly excluded.
            let rawSorted = rawScreenLines.filter { line in
                line.confidence >= options.minimumConfidence
                    && line.screenNormalizedBox.width >= 0.010
                    && line.screenNormalizedBox.height >= 0.008
                    && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.sorted { a, b in
                let rowTolerance = min(a.screenNormalizedBox.height, b.screenNormalizedBox.height) * 0.45
                if abs(a.screenNormalizedBox.midY - b.screenNormalizedBox.midY) <= rowTolerance {
                    return a.screenNormalizedBox.minX < b.screenNormalizedBox.minX
                }
                return a.screenNormalizedBox.minY < b.screenNormalizedBox.minY
            }
            guard !rawSorted.isEmpty else { continue }

            // Step 1: merge fragments that sit on the same visual line with a small horizontal gap.
            var mergedHorizontal: [RBRecognizedLine] = []
            for line in rawSorted {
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

            // Detect virtual keyboard rows on this screen (after same-row merge so split key rows like
            // "A B C D" + "E F G H" are also recognized as a single virtual keyboard row).
            var keyboardUnion = CGRect.null
            for line in mergedHorizontal where isVirtualKeyboardText(line.text) {
                keyboardUnion = keyboardUnion.isNull
                    ? line.screenNormalizedBox
                    : keyboardUnion.union(line.screenNormalizedBox)
            }
            let hasVirtualKeyboard = !keyboardUnion.isNull

            // Step 2: filter out virtual keyboard rows, player-typed name slots above a keyboard,
            // HUD score/meter noise, and OCR gibberish.
            let meaningfulLines = mergedHorizontal.filter { line in
                if isVirtualKeyboardText(line.text) {
                    return false
                }
                if hasVirtualKeyboard && isNameEntryInputSlot(line, keyboardBox: keyboardUnion) {
                    return false
                }
                return isMeaningfulGameText(line.text)
            }
            guard !meaningfulLines.isEmpty else { continue }

            // Step 3: cluster vertically adjacent lines into dialogue paragraphs / descriptions
            // without merging separate columns OR leapfrogging over an intervening line.
            var clusters: [[RBRecognizedLine]] = []
            for line in meaningfulLines {
                var matchedClusterIndex: Int?
                var bestVerticalGap = CGFloat.greatestFiniteMagnitude

                for idx in clusters.indices {
                    guard let lastInCluster = clusters[idx].last else { continue }
                    let clusterUnion = clusters[idx].reduce(lastInCluster.screenNormalizedBox) {
                        $0.union($1.screenNormalizedBox)
                    }
                    guard shouldMergeVertically(
                        previousLine: lastInCluster,
                        clusterUnion: clusterUnion,
                        nextLine: line,
                        options: options
                    ) else {
                        continue
                    }
                    // Anti-interleaving guard: never leapfrog over another cluster's line sitting vertically
                    // between `lastInCluster` and `line` in the same horizontal column.
                    if hasInterveningLine(
                        between: lastInCluster.screenNormalizedBox,
                        and: line.screenNormalizedBox,
                        excludingClusterIndex: idx,
                        clusters: clusters
                    ) {
                        continue
                    }
                    let gap = max(0, line.screenNormalizedBox.minY - lastInCluster.screenNormalizedBox.maxY)
                    if gap < bestVerticalGap {
                        bestVerticalGap = gap
                        matchedClusterIndex = idx
                    }
                }

                if let matchedClusterIndex {
                    clusters[matchedClusterIndex].append(line)
                } else {
                    clusters.append([line])
                }
            }

            // Step 3b: resolve any remaining bounding-box overlaps by unifying overlapping clusters
            // and re-sorting all lines strictly in top-to-bottom reading order.
            clusters = resolveOverlappingClusters(clusters)

            // Step 4: materialize grouped blocks with quality & corner-HUD noise gates, bounded per screen.
            var screenBlocks: [RBGroupedTextBlock] = []
            for cluster in clusters {
                guard screenBlocks.count < options.maxBlocksPerScreen else { break }
                let ordered = sortLinesInReadingOrder(cluster)
                guard let first = ordered.first else { continue }
                var text = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
                var unionBox = first.screenNormalizedBox
                var confSum = first.confidence
                for line in ordered.dropFirst() {
                    text = joinFragments(text, line.text, sameLine: false)
                    unionBox = unionBox.union(line.screenNormalizedBox)
                    confSum += line.confidence
                }
                let avgConf = confSum / Float(ordered.count)
                if isVirtualKeyboardText(text) || isLikelyOCRGibberish(text) {
                    continue
                }
                let overlayBox = mapScreenBoxToOverlay(
                    screenBox: unionBox,
                    screenOutputRect: screenOutputRect
                )
                if shouldSuppressNoisyBlock(
                    text: text,
                    lineCount: ordered.count,
                    averageConfidence: avgConf,
                    overlayBox: overlayBox
                ) {
                    continue
                }
                let block = RBGroupedTextBlock(
                    id: "s\(screenIndex)_b\(screenBlocks.count)",
                    text: text,
                    averageConfidence: avgConf,
                    screenNormalizedBox: unionBox,
                    overlayNormalizedBox: overlayBox,
                    screenIndex: screenIndex,
                    screenOutputRect: screenOutputRect,
                    lineCount: ordered.count
                )
                screenBlocks.append(block)
            }
            allBlocks.append(contentsOf: screenBlocks)
        }

        return allBlocks
    }

    private static func isNameEntryInputSlot(_ line: RBRecognizedLine, keyboardBox: CGRect) -> Bool {
        let box = line.screenNormalizedBox
        // Name input field sits directly above (or overlaps the top edge of) the virtual keyboard.
        guard box.maxY <= keyboardBox.minY + 0.06,
              box.minY >= keyboardBox.minY - 0.32
        else {
            return false
        }
        let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.contains("__") || trimmed.contains("--") {
            return true
        }
        // Prompt instructions normally end with sentence punctuation or contain multiple words ("Enter Master's name.").
        if let last = trimmed.last, ".?!:".contains(last) {
            return false
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        if tokens.count == 1 && trimmed.count <= 12 {
            return true
        }
        // Spaced character input slot like "C o r" or "A L E X".
        if tokens.count >= 2 && trimmed.count <= 16 {
            let singleCharTokens = tokens.filter { $0.count == 1 }.count
            if Double(singleCharTokens) / Double(tokens.count) >= 0.60 {
                return true
            }
        }
        return false
    }

    private static func sortLinesInReadingOrder(_ lines: [RBRecognizedLine]) -> [RBRecognizedLine] {
        lines.sorted { a, b in
            let rowTolerance = min(a.screenNormalizedBox.height, b.screenNormalizedBox.height) * 0.45
            if abs(a.screenNormalizedBox.midY - b.screenNormalizedBox.midY) <= rowTolerance {
                return a.screenNormalizedBox.minX < b.screenNormalizedBox.minX
            }
            return a.screenNormalizedBox.minY < b.screenNormalizedBox.minY
        }
    }

    private static func hasInterveningLine(
        between topBox: CGRect,
        and bottomBox: CGRect,
        excludingClusterIndex: Int,
        clusters: [[RBRecognizedLine]]
    ) -> Bool {
        let colMinX = min(topBox.minX, bottomBox.minX)
        let colMaxX = max(topBox.maxX, bottomBox.maxX)
        let gapMinY = topBox.maxY - 0.002
        let gapMaxY = bottomBox.minY + 0.002
        guard gapMaxY > gapMinY else { return false }

        for (idx, cluster) in clusters.enumerated() where idx != excludingClusterIndex {
            for other in cluster {
                let ob = other.screenNormalizedBox
                if ob.midY > gapMinY && ob.midY < gapMaxY {
                    let overlapX = min(colMaxX, ob.maxX) - max(colMinX, ob.minX)
                    if overlapX > 0.01 {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func clusterBoundingBox(_ cluster: [RBRecognizedLine]) -> CGRect {
        guard let first = cluster.first else { return .zero }
        return cluster.dropFirst().reduce(first.screenNormalizedBox) { $0.union($1.screenNormalizedBox) }
    }

    private static func resolveOverlappingClusters(_ input: [[RBRecognizedLine]]) -> [[RBRecognizedLine]] {
        var clusters = input
        var didMerge = true
        while didMerge && clusters.count > 1 {
            didMerge = false
            outer: for i in 0..<(clusters.count - 1) {
                let boxI = clusterBoundingBox(clusters[i])
                for j in (i + 1)..<clusters.count {
                    let boxJ = clusterBoundingBox(clusters[j])
                    if RBTranslationStabilizer.overlapRatio(boxI, boxJ) >= 0.20 {
                        clusters[i] = sortLinesInReadingOrder(clusters[i] + clusters[j])
                        clusters.remove(at: j)
                        didMerge = true
                        break outer
                    }
                }
            }
        }
        return clusters
    }

    private static func shouldSuppressNoisyBlock(
        text: String,
        lineCount: Int,
        averageConfidence: Float,
        overlayBox: CGRect
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCJK = trimmed.unicodeScalars.contains(where: isCJKScalar)
        let words = trimmed.split(whereSeparator: \.isWhitespace)

        // 1. Suppress isolated tiny low-confidence sprite/cloud hallucinations (e.g. "Demi-cadrati").
        if lineCount == 1 && !hasCJK && words.count <= 2 && trimmed.count <= 14 && averageConfidence < 0.48 {
            return true
        }

        // 2. Suppress noisy corner HUD strips (e.g. sparkling icon + town name + health bar pips
        //    such as "[SIMOFILLMORE ANGE TITI" / "CSIMJFILLMORE ANGEL III") while preserving
        //    full-width top dialogue boxes and clean high-confidence menus.
        let isCornerTopHUD = overlayBox.maxY <= 0.13 && overlayBox.width <= 0.46
        if isCornerTopHUD && !hasCJK && lineCount <= 2 && trimmed.count <= 32 {
            if averageConfidence < 0.62 {
                return true
            }
            if trimmed.contains("[") || trimmed.contains("]") || trimmed.contains("|") {
                return true
            }
            // Repeated bar glyphs misread as "III" / "lll" or a glued >= 11-char ALL-CAPS icon+name token.
            if trimmed.contains("III") || trimmed.contains("lll") {
                return true
            }
            let hasGluedAllCapsToken = words.contains { word in
                word.count >= 11
                    && word.allSatisfy { $0.isUppercase && $0.isASCII }
                    && words.count <= 3
            }
            if hasGluedAllCapsToken {
                return true
            }
        }

        return false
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

        // Guard against merging a separate narrow indented label/input field beneath a completed sentence
        // (e.g. a typed player name "Cor" under "Please enter Master's name.").
        let prevTrimmed = previousLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lastChar = prevTrimmed.last, ".?!:".contains(lastChar),
           verticalGap > maxH * 0.65,
           nb.width < clusterUnion.width * 0.45,
           abs(clusterUnion.minX - nb.minX) > 0.08,
           abs(clusterUnion.midX - nb.midX) > 0.08
        {
            return false
        }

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
