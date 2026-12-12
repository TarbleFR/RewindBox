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
            maxVerticalGapFactor: 1.15,
            maxHeightRatio: 2.25,
            minHorizontalOverlapOrMargin: 0.04,
            maxBlocksPerScreen: 20
        )

        public init(
            minimumConfidence: Float = 0.35,
            maxVerticalGapFactor: CGFloat = 1.15,
            maxHeightRatio: CGFloat = 2.25,
            minHorizontalOverlapOrMargin: CGFloat = 0.04,
            maxBlocksPerScreen: Int = 20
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
    /// trademark superscripts like `TM`/`SM`, HUD meter bars, or a single hallucinated CJK glyph glued to
    /// score digits such as `"泰98869888"`).
    public static func isMeaningfulGameText(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let compactLower = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "()[]., "))
            .lowercased()
        if compactLower == "tm" || compactLower == "sm" || compactLower == "®" || compactLower == "©" {
            return false
        }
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

    private static let hudKeywordTokens: Set<String> = [
        "score", "hiscore", "hi-score", "time", "timer", "player", "life", "lives",
        "hp", "mp", "sp", "ep", "ap", "gp", "cp", "tp", "xp", "exp", "lv", "lvl",
        "stage", "world", "round", "wave", "zone", "act", "sim", "boss", "enemy", "angel",
        "coin", "coins", "ring", "rings", "gold", "gil", "ammo", "fuel", "lap", "pos",
        "combo", "bonus", "pts", "pt", "fps", "emu", "gpu", "cpu", "ram", "bat", "jit",
        "1up", "2up", "3up", "p1", "p2", "p3", "p4", "1p", "2p",
        // Common retro bitmap OCR mutations of bracketed HUD tags like [ACT] / [SIM]
        "cactj", "cact", "actj", "acta", "actl", "csimj", "csim", "simj", "ange",
    ]

    private static let hudPairedCompanionTokens: Set<String> = [
        "actor", "odi", "wil", "off", "on", "mo", "mb", "gb", "ms", "hz", "max", "min",
    ]

    private static let cjkHUDTokens: Set<String> = [
        "スコア", "タイム", "プレイヤー", "ライフ", "ステージ", "ワールド",
        "残機", "得点", "時間", "体力", "魔力", "レベル", "コイン", "リング",
    ]

    private static let preservedTranslationAcronyms: Set<String> = [
        "ok", "hp", "mp", "sp", "lv", "xp", "exp", "vs", "tv", "2d", "3d", "ko", "ai",
        "rpg", "fps", "cpu", "gpu", "ram", "rom", "bgm", "sfx", "lcd", "crt", "rgb",
        "ps1", "ps2", "ps3", "psp", "3ds", "nds", "gba", "gbc", "nes", "snes", "n64",
        "gc", "wii", "pc", "ui", "hud", "dlc", "hd", "sd", "usa", "eur", "jpn", "pal",
        "ntsc", "tm", "sm", "ii", "iii", "iv", "vi", "vii", "viii", "ix", "xi", "xii",
        "xiii", "xiv", "xv", "xvi",
    ]

    private static let buttonPromptVerbs: Set<String> = [
        "press", "push", "hold", "tap", "hit", "release", "use", "button",
    ]

    /// Detects active in-game HUD status strips (top or thin bottom edge bars carrying scores,
    /// timers, lives/multipliers, health gauges, player badges, or diagnostic counters — e.g.
    /// ActRaiser's `[ACT] x03 TIME 299 SCORE 0 / PLAYER ||||||||`) so gameplay HUDs are never
    /// translated into noisy flickering boxes, while preserving menus, titles, prompts, and
    /// full-screen RPG status sheets.
    public static func isGameplayHUD(
        _ raw: String,
        overlayBox: CGRect,
        lineCount: Int = 1,
        averageConfidence: Float = 1.0
    ) -> Bool {
        let inTopHUDBand = overlayBox.maxY <= 0.195
        let inBottomHUDBand = overlayBox.minY >= 0.89 && overlayBox.height <= 0.09
        guard inTopHUDBand || inBottomHUDBand else { return false }
        guard lineCount <= 2 else { return false }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }

        let hasCJK = trimmed.unicodeScalars.contains(where: isCJKScalar)
        let rawTokens = trimmed
            .components(separatedBy: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":")))
            .filter { !$0.isEmpty }
        guard !rawTokens.isEmpty else { return false }

        // 1. Explicit HUD bracket / pipe / repeated-gauge OCR artifacts inside the HUD band.
        if !hasCJK {
            if trimmed.contains("[") || trimmed.contains("]") || trimmed.contains("|") {
                return true
            }
            if trimmed.contains("III") || trimmed.contains("lll") || trimmed.contains("0000") || trimmed.contains("OOOO") {
                return true
            }
        }

        let stripChars = CharacterSet(charactersIn: ".,!?;()[]{}<>\"'|-=_•%♥❤★☆")
        var letterCount = 0
        var digitCount = 0
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.letters.contains(scalar) {
                letterCount += 1
            } else if CharacterSet.decimalDigits.contains(scalar) {
                digitCount += 1
            }
        }

        var hudKeywordCount = 0
        var counterOrDigitTokenCount = 0
        var gaugeTokenCount = 0
        var pairedNoiseCount = 0
        var mixedCaseProseWords = 0
        var shortAllCapsCount = 0
        var gluedAllCapsCount = 0

        let gaugeGlyphSet = CharacterSet(charactersIn: "Il1|T!i0Oo")

        for rawTok in rawTokens {
            let clean = rawTok.trimmingCharacters(in: stripChars)
            guard !clean.isEmpty else { continue }
            let lower = clean.lowercased()

            if isMultiplierOrPlayerBadge(clean) || isFractionCounter(clean) {
                counterOrDigitTokenCount += 1
                continue
            }

            if clean.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) || $0 == "," || $0 == "." }),
               clean.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
            {
                counterOrDigitTokenCount += 1
                continue
            }

            if hudKeywordTokens.contains(lower) || cjkHUDTokens.contains(clean) {
                hudKeywordCount += 1
                continue
            }

            if clean.count >= 4,
               clean.unicodeScalars.allSatisfy({ gaugeGlyphSet.contains($0) }),
               (clean.contains("I") || clean.contains("l") || clean.contains("|") || clean.contains("0") || clean.contains("1"))
            {
                gaugeTokenCount += 1
                continue
            }

            if hudPairedCompanionTokens.contains(lower) {
                pairedNoiseCount += 1
                continue
            }

            let asciiLetters = clean.filter { $0.isLetter && $0.isASCII }
            let allUpper = !asciiLetters.isEmpty && asciiLetters.allSatisfy(\.isUppercase)
            if allUpper && clean.count >= 11 && rawTokens.count <= 3 {
                gluedAllCapsCount += 1
            } else if allUpper && clean.count <= 10 {
                shortAllCapsCount += 1
            } else if asciiLetters.contains(where: \.isLowercase) && clean.count >= 3 {
                mixedCaseProseWords += 1
            }
        }

        let effectiveTokenCount = max(1, rawTokens.count)

        // 2. Any gauge-bar token (e.g. "0000000I", "TITI", "0O0I") or glued badge ("SIMOFILLMORE") in HUD band.
        if gaugeTokenCount >= 1 || gluedAllCapsCount >= 1 {
            return true
        }

        // 3. Multiplier / fraction / score-digit counters paired with HUD labels or high numeric density
        //    (e.g. "TIME 299", "x03 TIME 269", "SCORE 0", "ACTA X03 TIME 260 PLAYER WIL", "FPS 50.0 100 %").
        if counterOrDigitTokenCount >= 1 {
            if hudKeywordCount >= 1 {
                return true
            }
            if rawTokens.contains(where: { isMultiplierOrPlayerBadge($0.trimmingCharacters(in: stripChars)) || isFractionCounter($0.trimmingCharacters(in: stripChars)) }) {
                return true
            }
            let digitRatio = Double(digitCount) / Double(max(1, letterCount + digitCount))
            if digitCount >= 2 && digitRatio >= 0.25 && mixedCaseProseWords <= 1 {
                return true
            }
        }

        // 4. Pure HUD-label lines even without digits (e.g. "PLAYER", "ACT", "ACT.", "SCORE", "TIME",
        //    "CACTJ PLAYER ODI", "ACTOR PLAYER", "PLAYER OR", "JIT off") while keeping legitimate
        //    mixed-case or multi-word menu headers like "Player Select", "Stage Select", "World Map",
        //    "Time Attack", "To Move", "Fight", "Master's Status".
        if hudKeywordCount >= 1 {
            if hasCJK && hudKeywordCount == effectiveTokenCount {
                return true
            }
            if !hasCJK && mixedCaseProseWords == 0 {
                if hudKeywordCount + pairedNoiseCount == effectiveTokenCount {
                    return true
                }
                // Single HUD keyword paired with a tiny 1-2 letter OCR tail (e.g. "PLAYER OR" / "PLAYER OU").
                if effectiveTokenCount <= 2,
                   rawTokens.contains(where: { $0.trimmingCharacters(in: stripChars).count <= 2 })
                {
                    return true
                }
                // Compact corner HUD badge (e.g. "FILLMORE ANGEL" in top-left corner).
                if inTopHUDBand && overlayBox.maxY <= 0.13 && overlayBox.width <= 0.46
                    && effectiveTokenCount <= 3
                    && hudKeywordCount + pairedNoiseCount + shortAllCapsCount == effectiveTokenCount
                    && !rawTokens.contains(where: { ["select", "map", "menu", "mode", "attack", "rush", "options", "status"].contains($0.trimmingCharacters(in: stripChars).lowercased()) })
                {
                    return true
                }
            }
        }

        // 5. Low-confidence non-prose noise in the top corner HUD band.
        if inTopHUDBand && overlayBox.maxY <= 0.14 && overlayBox.width <= 0.46
            && !hasCJK && trimmed.count <= 32 && averageConfidence < 0.62 && mixedCaseProseWords <= 1
        {
            return true
        }

        return false
    }

    private static func isMultiplierOrPlayerBadge(_ token: String) -> Bool {
        let chars = Array(token)
        guard chars.count >= 2 && chars.count <= 4 else { return false }
        let first = chars[0]
        if first == "x" || first == "X" || first == "×" {
            return chars.dropFirst().allSatisfy(\.isNumber)
        }
        let lower = token.lowercased()
        if lower == "1up" || lower == "2up" || lower == "3up"
            || lower == "p1" || lower == "p2" || lower == "p3" || lower == "p4"
            || lower == "1p" || lower == "2p"
        {
            return true
        }
        return false
    }

    private static func isFractionCounter(_ token: String) -> Bool {
        let parts = token.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return false }
        return parts[0].allSatisfy(\.isNumber) && parts[1].allSatisfy(\.isNumber)
    }

    /// Normalizes ALL-CAPS Latin retro game strings into natural Sentence Case before querying
    /// Apple Translation so neural MT stops splitting compound proper nouns (e.g. `FILLMORE` ->
    /// `Fillmore` instead of `REMPLIR PLUS`) or misinterpreting ALL-CAPS labels (`ACT-1` -> `Act-1`,
    /// `ALL RIGHTS RESERVED` -> `All rights reserved`), while preserving acronyms (`HP`, `MP`, `OK`,
    /// `RPG`, `3DS`, `III`) and controller button letters (`B`, `X`, `Y`, `L`, `R`).
    public static func normalizeForTranslation(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        guard !trimmed.unicodeScalars.contains(where: isCJKScalar) else { return trimmed }
        guard isAllCapsLatin(trimmed) else { return trimmed }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return trimmed }

        var out: [String] = []
        out.reserveCapacity(tokens.count)
        var capitalizeNext = true
        var previousWordLower = ""

        for token in tokens {
            let transformed = normalizeAllCapsToken(
                token,
                capitalizeStart: capitalizeNext || tokens.count == 1,
                previousWordLower: previousWordLower
            )
            out.append(transformed)

            let cleanLower = token
                .trimmingCharacters(in: .punctuationCharacters)
                .lowercased()
            previousWordLower = cleanLower

            if let last = token.last, ".!?:".contains(last) {
                capitalizeNext = true
            } else {
                capitalizeNext = false
            }
        }
        return out.joined(separator: " ")
    }

    private static func normalizeAllCapsToken(
        _ token: String,
        capitalizeStart: Bool,
        previousWordLower: String
    ) -> String {
        // Handle slash-separated tokens (e.g. "ENIX/QUINTET" -> "Enix/Quintet", "HP/MP" -> "HP/MP").
        if token.contains("/") {
            let parts = token.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            return parts.map {
                normalizeAllCapsToken($0, capitalizeStart: true, previousWordLower: "")
            }.joined(separator: "/")
        }
        // Handle hyphen-separated tokens (e.g. "ACT-1" -> "Act-1", "HI-SCORE" -> "Hi-score").
        if token.contains("-") && token.count >= 3 {
            let parts = token.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            return parts.enumerated().map { idx, part in
                normalizeAllCapsToken(
                    part,
                    capitalizeStart: idx == 0 ? capitalizeStart : false,
                    previousWordLower: ""
                )
            }.joined(separator: "-")
        }

        let coreLower = token.trimmingCharacters(in: .punctuationCharacters).lowercased()
        guard !coreLower.isEmpty else { return token }

        if preservedTranslationAcronyms.contains(coreLower) {
            return token
        }

        // Preserve English pronoun "I" and its contractions ("I'M", "I'LL", "I'VE", "I'D").
        if coreLower == "i" || coreLower == "i'm" || coreLower == "i'll" || coreLower == "i've" || coreLower == "i'd" {
            return capitalizeFirstLetter(of: token.lowercased())
        }

        // Preserve single-letter controller buttons (B, X, Y, L, R, Z, and A after button verbs like "PRESS A").
        if coreLower.count == 1, let first = coreLower.first, first.isLetter {
            if coreLower != "a" || buttonPromptVerbs.contains(previousWordLower) {
                return token
            }
        }

        let lower = token.lowercased()
        if capitalizeStart {
            return capitalizeFirstLetter(of: lower)
        }
        return lower
    }

    private static func capitalizeFirstLetter(of text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var didCapitalize = false
        for ch in text {
            if !didCapitalize && ch.isLetter {
                result.append(contentsOf: ch.uppercased())
                didCapitalize = true
            } else {
                result.append(ch)
            }
        }
        return result
    }

    /// Groups recognized lines per screen into ordered, strictly non-overlapping `RBGroupedTextBlock`s.
    public static func group(lines: [RBRecognizedLine], options: Options = .default) -> [RBGroupedTextBlock] {
        let byScreenRaw = Dictionary(grouping: lines, by: \.screenIndex)
        var allBlocks: [RBGroupedTextBlock] = []

        for screenIndex in byScreenRaw.keys.sorted() {
            guard let rawScreenLines = byScreenRaw[screenIndex], !rawScreenLines.isEmpty else { continue }
            let screenOutputRect = rawScreenLines[0].screenOutputRect
            let screenSourceRect = rawScreenLines[0].screenSourceRect

            // Step 0: sort raw lines using strict transitive visual-row ordering and detect virtual-keyboard
            // regions on this screen BEFORE filtering so character-entry grids AND the player's typed name
            // slot above them are cleanly excluded.
            let rawFiltered = rawScreenLines.filter { line in
                line.confidence >= options.minimumConfidence
                    && line.screenNormalizedBox.width >= 0.010
                    && line.screenNormalizedBox.height >= 0.008
                    && !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let rawSorted = sortLinesInReadingOrder(rawFiltered)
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
                        screenOutputRect: screenOutputRect,
                        screenSourceRect: screenSourceRect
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
            let expandedKeyboardZone = hasVirtualKeyboard
                ? keyboardUnion.insetBy(dx: -0.06, dy: -0.025)
                : CGRect.null

            // Step 2: filter out virtual keyboard rows, stray fragments inside the detected keyboard grid
            // (e.g. cursor-split "CD AB"), player-typed name slots above a keyboard, gameplay HUD strips,
            // and OCR gibberish.
            let meaningfulLines = mergedHorizontal.filter { line in
                if isVirtualKeyboardText(line.text) {
                    return false
                }
                if hasVirtualKeyboard {
                    if RBTranslationStabilizer.overlapRatio(line.screenNormalizedBox, expandedKeyboardZone) >= 0.35 {
                        return false
                    }
                    if isNameEntryInputSlot(line, keyboardBox: keyboardUnion) {
                        return false
                    }
                }
                let lineOverlayBox = mapScreenBoxToOverlay(
                    screenBox: line.screenNormalizedBox,
                    screenOutputRect: screenOutputRect
                )
                if isGameplayHUD(
                    line.text,
                    overlayBox: lineOverlayBox,
                    lineCount: 1,
                    averageConfidence: line.confidence
                ) {
                    return false
                }
                return isMeaningfulGameText(line.text)
            }
            guard !meaningfulLines.isEmpty else { continue }

            // Step 3: cluster vertically adjacent lines into dialogue paragraphs / descriptions
            // without merging discrete menu options, stat rows, separate columns, or leapfrogging lines.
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

            // Step 4: materialize structured blocks preserving paragraph breaks, leading markers,
            // horizontal alignment, and source-buffer ROI boxes.
            var screenBlocks: [RBGroupedTextBlock] = []
            for cluster in clusters {
                guard screenBlocks.count < options.maxBlocksPerScreen else { break }
                let ordered = sortLinesInReadingOrder(cluster)
                guard let first = ordered.first else { continue }
                var unionBox = first.screenNormalizedBox
                var confSum = first.confidence
                for line in ordered.dropFirst() {
                    unionBox = unionBox.union(line.screenNormalizedBox)
                    confSum += line.confidence
                }
                let avgConf = confSum / Float(ordered.count)
                let segments = buildSegments(from: ordered)
                let text = segments.map { $0.leadingMarker + $0.text + $0.trailingSeparator }.joined()
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                if isVirtualKeyboardText(text) || isLikelyOCRGibberish(text) {
                    continue
                }
                let overlayBox = mapScreenBoxToOverlay(
                    screenBox: unionBox,
                    screenOutputRect: screenOutputRect
                )
                let sourceBox = mapScreenBoxToOverlay(
                    screenBox: unionBox,
                    screenOutputRect: screenSourceRect
                )
                if shouldSuppressNoisyBlock(
                    text: text,
                    lineCount: ordered.count,
                    averageConfidence: avgConf,
                    overlayBox: overlayBox
                ) {
                    continue
                }
                let alignment = inferTextAlignment(ordered: ordered, unionBox: unionBox)
                let block = RBGroupedTextBlock(
                    id: "s\(screenIndex)_b\(screenBlocks.count)",
                    text: text,
                    averageConfidence: avgConf,
                    screenNormalizedBox: unionBox,
                    overlayNormalizedBox: overlayBox,
                    screenIndex: screenIndex,
                    screenOutputRect: screenOutputRect,
                    lineCount: ordered.count,
                    sourceNormalizedBox: sourceBox,
                    segments: segments,
                    textAlignment: alignment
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

    /// Strict transitive reading-order sort: sorts deterministically by vertical center, groups
    /// fragments sharing a visual row (substantial vertical overlap or common baseline), and sorts
    /// each row left-to-right so mixed-height lines can never invert word order.
    private static func sortLinesInReadingOrder(_ lines: [RBRecognizedLine]) -> [RBRecognizedLine] {
        guard lines.count > 1 else { return lines }
        let byY = lines.sorted { a, b in
            let ba = a.screenNormalizedBox
            let bb = b.screenNormalizedBox
            if abs(ba.midY - bb.midY) > 0.0001 {
                return ba.midY < bb.midY
            }
            if abs(ba.minX - bb.minX) > 0.0001 {
                return ba.minX < bb.minX
            }
            return ba.minY < bb.minY
        }

        var rows: [(unionBox: CGRect, items: [RBRecognizedLine])] = []
        rows.reserveCapacity(byY.count)
        for line in byY {
            let lb = line.screenNormalizedBox
            if let lastIdx = rows.indices.last {
                let rb = rows[lastIdx].unionBox
                let minH = min(rb.height, lb.height)
                let maxH = max(rb.height, lb.height)
                let overlapY = min(rb.maxY, lb.maxY) - max(rb.minY, lb.minY)
                let sameBaseline = overlapY >= minH * 0.25 && abs(rb.maxY - lb.maxY) <= maxH * 0.30
                if minH > 0, (overlapY >= minH * 0.45 || sameBaseline) {
                    rows[lastIdx].items.append(line)
                    rows[lastIdx].unionBox = rb.union(lb)
                    continue
                }
            }
            rows.append((unionBox: lb, items: [line]))
        }

        var result: [RBRecognizedLine] = []
        result.reserveCapacity(byY.count)
        for row in rows {
            let sortedRow = row.items.sorted { a, b in
                let ba = a.screenNormalizedBox
                let bb = b.screenNormalizedBox
                if abs(ba.minX - bb.minX) > 0.0001 {
                    return ba.minX < bb.minX
                }
                return ba.minY < bb.minY
            }
            result.append(contentsOf: sortedRow)
        }
        return result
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

        // 1. Suppress isolated tiny low-confidence sprite/cloud hallucinations (e.g. "Demi-cadrati")
        //    without touching legitimate clean single-word menu items ("Fight", "No", "Yes", "Other").
        if lineCount == 1 && !hasCJK && words.count <= 2 && trimmed.count <= 14 {
            if averageConfidence < 0.48 {
                return true
            }
            let hasSuspiciousSpritePunct = trimmed.contains("-") || trimmed.contains(":") || trimmed.contains(";")
            if hasSuspiciousSpritePunct && overlayBox.width <= 0.12 && overlayBox.height <= 0.045 && averageConfidence < 0.65 {
                return true
            }
        }

        // 2. Suppress in-game gameplay HUD bars (top & thin bottom status strips, life/time/score/player
        //    counters, and gauge artifacts) across all retro and modern consoles.
        if isGameplayHUD(
            trimmed,
            overlayBox: overlayBox,
            lineCount: lineCount,
            averageConfidence: averageConfidence
        ) {
            return true
        }

        return false
    }

    private static let leadingBulletScalars: Set<UnicodeScalar> = [
        "▶", "►", "▸", "▷", "▻", "➤", "➢", "➔", "→", "⇒",
        "•", "●", "○", "◆", "◇", "▪", "▫", "■", "□", "★", "☆",
        ">", "-", "*", "–", "—",
    ]

    /// Extracts an explicit leading UI cursor, bullet, or list number (`▶ `, `• `, `> `, `- `, `1. `, `2) `)
    /// so translation transforms only the textual body while preserving the exact visual prefix.
    public static func extractLeadingMarker(_ raw: String) -> (marker: String, body: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3 else { return nil }

        // 1. Symbolic bullet / cursor prefix (e.g. "▶ Story mode", "• Normal", "> Attack", "- Item").
        if let firstScalar = trimmed.unicodeScalars.first, leadingBulletScalars.contains(firstScalar) {
            let firstChar = String(firstScalar)
            let rest = trimmed.dropFirst()
            // Require whitespace after ASCII punctuation markers (`-`, `*`, `>`) so negative numbers or
            // hyphenated words aren't misclassified, while allowing tight icon bullets (`▶Normal`).
            let isAsciiPunct = (firstScalar == "-" || firstScalar == "*" || firstScalar == ">")
            if isAsciiPunct && !(rest.first?.isWhitespace ?? false) {
                return nil
            }
            let body = rest.trimmingCharacters(in: .whitespaces)
            guard !body.isEmpty, isMeaningfulGameText(body) else { return nil }
            return (firstChar + " ", body)
        }

        // 2. Numbered list item prefix (e.g. "1. New Game", "2) Options", "12. Save").
        var idx = trimmed.startIndex
        var digitCount = 0
        while idx < trimmed.endIndex, trimmed[idx].isNumber, digitCount < 3 {
            digitCount += 1
            idx = trimmed.index(after: idx)
        }
        if digitCount > 0, idx < trimmed.endIndex, (trimmed[idx] == "." || trimmed[idx] == ")") {
            let afterPunct = trimmed.index(after: idx)
            if afterPunct < trimmed.endIndex, trimmed[afterPunct].isWhitespace {
                let marker = String(trimmed[..<afterPunct]) + " "
                let body = trimmed[afterPunct...].trimmingCharacters(in: .whitespaces)
                if !body.isEmpty && isMeaningfulGameText(body) {
                    return (marker, body)
                }
            }
        }

        return nil
    }

    private static let latinContinuationEndWords: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "by", "for", "from", "with", "into", "onto",
        "and", "or", "but", "nor", "as", "if", "that", "this", "these", "those", "which", "who",
        "your", "my", "our", "his", "her", "its", "their",
        "is", "are", "was", "were", "be", "been", "being", "will", "would", "shall", "should",
        "can", "could", "may", "might", "must", "have", "has", "had", "do", "does", "did", "not",
        "de", "du", "des", "la", "le", "les", "un", "une", "et", "ou", "au", "aux", "pour", "par", "avec", "dans", "sur",
    ]

    private static let cjkContinuationEndScalars: Set<UnicodeScalar> = [
        "を", "が", "は", "に", "で", "と", "の", "も", "て", "へ", "や",
        "、", "，", "「", "『", "（", "ー", "…",
    ]

    private static func startsWithLowercaseContinuation(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for ch in trimmed {
            if ch.isLetter {
                return ch.isLowercase
            }
            if ch.isNumber {
                return false
            }
        }
        return false
    }

    private static func endsWithContinuationCue(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasSuffix("-") || trimmed.hasSuffix(",") || trimmed.hasSuffix(";") {
            return true
        }
        if let lastScalar = trimmed.unicodeScalars.last, cjkContinuationEndScalars.contains(lastScalar) {
            return true
        }
        if let lastWord = trimmed.split(whereSeparator: \.isWhitespace).last {
            let clean = String(lastWord).trimmingCharacters(in: .punctuationCharacters)
            // Keep Title-Case menu toggles like "Sound On" / "Log In" distinct from lowercase prose continuations
            // like "put faith in\nFillmore."
            let startsCapitalized = clean.first?.isUppercase ?? false
            if !startsCapitalized && latinContinuationEndWords.contains(clean.lowercased()) {
                return true
            }
        }
        return false
    }

    private static func endsWithSentenceTerminator(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return ".!?。！？…".contains(last)
    }

    private static func isAllCapsLatin(_ raw: String) -> Bool {
        var latinLetters = 0
        for ch in raw where ch.isLetter && ch.isASCII {
            latinLetters += 1
            if ch.isLowercase {
                return false
            }
        }
        return latinLetters >= 3
    }

    private static func countLatinLetters(_ raw: String) -> Int {
        raw.reduce(into: 0) { count, ch in
            if ch.isLetter && ch.isASCII { count += 1 }
        }
    }

    private static func isShortStandaloneLabel(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        if endsWithSentenceTerminator(trimmed) || endsWithContinuationCue(trimmed) {
            return false
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        return words.count >= 1 && words.count <= 3
    }

    private static func isPureNumericOrCounter(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var digits = 0
        var letters = 0
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.decimalDigits.contains(scalar) {
                digits += 1
            } else if CharacterSet.letters.contains(scalar) {
                letters += 1
            }
        }
        return digits > 0 && letters == 0
    }

    /// Detects tabular stat / key-value rows (e.g. "LV 01 HP 08", "SP 020 MP 00", "Next 0080", "ATK: 42")
    /// that must stay on separate lines rather than collapsing into prose.
    private static func isTabularStatLine(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 34 else { return false }
        if endsWithSentenceTerminator(trimmed) { return false }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard tokens.count >= 2 && tokens.count <= 5 else { return false }

        var numericTokens = 0
        var wordTokens = 0
        for tok in tokens {
            let s = String(tok).trimmingCharacters(in: CharacterSet(charactersIn: ":/-+x×%"))
            guard !s.isEmpty else { continue }
            if s.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) {
                numericTokens += 1
            } else {
                wordTokens += 1
            }
        }
        if numericTokens >= 2 {
            return true
        }
        // Single short label paired with a numeric value (e.g. "Next 0080", "Total 0000", "ATK: 42", "LV 01").
        if numericTokens == 1 && wordTokens == 1 {
            return true
        }
        return false
    }

    private static func isShortCJKMenuOption(_ raw: String, boxWidth: CGFloat) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, boxWidth <= 0.34 else { return false }
        let cjkCount = trimmed.unicodeScalars.filter(isCJKScalar).count
        guard cjkCount >= 1 else { return false }
        let nonSpaceCount = trimmed.filter { !$0.isWhitespace }.count
        guard nonSpaceCount <= 6 else { return false }
        if endsWithContinuationCue(trimmed) || endsWithSentenceTerminator(trimmed) {
            return false
        }
        return true
    }

    /// Determines whether two vertically adjacent lines represent distinct UI elements (menu options,
    /// title/copyright lines, stat rows, or bulleted items) that must remain separate blocks at their
    /// original coordinates instead of merging into one prose paragraph.
    private static func shouldStaySeparateStructurally(
        previousLine: RBRecognizedLine,
        nextLine: RBRecognizedLine,
        verticalGap: CGFloat,
        maxH: CGFloat
    ) -> Bool {
        let prevText = previousLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextText = nextLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pb = previousLine.screenNormalizedBox
        let nb = nextLine.screenNormalizedBox

        // 1. Explicit cursor / bullet / numbered-list markers always start a distinct menu/list entry.
        if extractLeadingMarker(nextText) != nil {
            return true
        }
        if extractLeadingMarker(prevText) != nil
            && !startsWithLowercaseContinuation(nextText)
            && isShortStandaloneLabel(nextText)
        {
            return true
        }

        // 2. Tabular status / key-value rows (e.g. "LV 01 HP 08", "Next 0080", "Total 0000") stay separate.
        if isTabularStatLine(prevText) || isTabularStatLine(nextText) {
            return true
        }

        // 3. Distinct typography / casing transition (e.g. Title Case "Action mode" above ALL-CAPS
        //    "ALL RIGHTS RESERVED") never merges across UI zones.
        let prevAllCaps = isAllCapsLatin(prevText)
        let nextAllCaps = isAllCapsLatin(nextText)
        if prevAllCaps != nextAllCaps,
           countLatinLetters(prevText) >= 4,
           countLatinLetters(nextText) >= 4,
           !endsWithContinuationCue(prevText),
           !startsWithLowercaseContinuation(nextText)
        {
            return true
        }

        // 4. Short CJK menu lists ("初級" / "中級" / "上級", "たたかう" / "まほう" / "どうぐ").
        if isShortCJKMenuOption(prevText, boxWidth: pb.width)
            && isShortCJKMenuOption(nextText, boxWidth: nb.width)
        {
            return true
        }

        // 5. Stacked short Latin/Cyrillic menu options or title/copyright lines.
        if !endsWithContinuationCue(prevText) && !startsWithLowercaseContinuation(nextText) {
            // 5a. Mixed/Title-case short standalone labels (e.g. "Beginner" / "Normal" / "Expert",
            //     "Story mode" / "Action mode", "New Game" / "Continue" / "Return to Main Menu", "Magic" / "Item").
            let bothCentered = abs(pb.midX - nb.midX) <= 0.055
                && abs(pb.minX - nb.minX) >= 0.015
            if !prevAllCaps && !nextAllCaps && isShortStandaloneLabel(prevText) {
                if isShortStandaloneLabel(nextText) {
                    return true
                }
                if !endsWithSentenceTerminator(nextText),
                   nextText.count <= 34,
                   (bothCentered || verticalGap >= maxH * 0.28)
                {
                    return true
                }
            }

            // 5b. ALL-CAPS stacked menu items or centered title/copyright lines:
            //     - centered lines with differing widths (e.g. "ALL RIGHTS RESERVED" / "COPYRIGHT ..."),
            //     - OR compact <=2-word menu entries ("NEW GAME" / "CONTINUE" / "OPTIONS", "YES" / "NO"),
            //     while preserving left-aligned multi-word ALL-CAPS wrapped dialogue ("THE DARK LORD" / "HAS RETURNED").
            if prevAllCaps && nextAllCaps {
                let screenCenteredDistinctWidth = abs(pb.midX - 0.5) <= 0.075
                    && abs(nb.midX - 0.5) <= 0.075
                    && abs(pb.width - nb.width) >= 0.03
                if bothCentered || screenCenteredDistinctWidth {
                    return true
                }
                let prevWords = prevText.split(whereSeparator: \.isWhitespace).count
                let nextWords = nextText.split(whereSeparator: \.isWhitespace).count
                if prevWords <= 2 && nextWords <= 2
                    && prevText.count <= 22 && nextText.count <= 22
                    && pb.width <= 0.48 && nb.width <= 0.48
                {
                    return true
                }
            }
        }

        // 6. Significant font-size jump between non-continuation lines (e.g. header title above body text).
        let minH = min(pb.height, nb.height)
        if minH > 0, (maxH / minH) > 1.55, !startsWithLowercaseContinuation(nextText), verticalGap >= maxH * 0.20 {
            return true
        }

        return false
    }

    /// Segments an ordered multi-line cluster into logical translatable paragraphs/entries while
    /// strictly preserving intentional line breaks (`\n`, `\n\n`) and leading markers (`▶ `, `1. `).
    private static func buildSegments(from ordered: [RBRecognizedLine]) -> [RBStructuredTextSegment] {
        guard !ordered.isEmpty else { return [] }
        let blockMaxWidth = ordered.map(\.screenNormalizedBox.width).max() ?? 0.0

        var gaps: [CGFloat] = []
        if ordered.count >= 2 {
            gaps.reserveCapacity(ordered.count - 1)
            for i in 1..<ordered.count {
                gaps.append(max(0, ordered[i].screenNormalizedBox.minY - ordered[i - 1].screenNormalizedBox.maxY))
            }
        }
        let sortedGaps = gaps.sorted()
        let medianGap: CGFloat = sortedGaps.isEmpty ? 0 : sortedGaps[sortedGaps.count / 2]

        var paragraphs: [(lines: [RBRecognizedLine], separatorAfter: String)] = []
        var currentLines: [RBRecognizedLine] = [ordered[0]]

        for i in 1..<ordered.count {
            let prev = ordered[i - 1]
            let curr = ordered[i]
            let pb = prev.screenNormalizedBox
            let cb = curr.screenNormalizedBox
            let maxH = max(pb.height, cb.height)
            let gap = max(0, cb.minY - pb.maxY)
            let prevTrim = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let currTrim = curr.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let currLowerCont = startsWithLowercaseContinuation(currTrim)

            let prevWithoutTrailingComma = prevTrim.hasSuffix(",")
                ? String(prevTrim.dropLast()).trimmingCharacters(in: .whitespaces)
                : prevTrim
            let separator: String?
            if ordered.count >= 3, medianGap > 0.002, gap >= max(medianGap * 1.65, maxH * 0.55) {
                separator = "\n\n"
            } else if extractLeadingMarker(currTrim) != nil {
                separator = "\n"
            } else if (prevTrim.hasSuffix(":") || prevTrim.hasSuffix("：")),
                      (prevTrim.count <= 24 || pb.width < blockMaxWidth * 0.65)
            {
                separator = "\n"
            } else if endsWithSentenceTerminator(prevTrim),
                      !currLowerCont,
                      pb.width < blockMaxWidth * 0.80
            {
                separator = "\n"
            } else if !currLowerCont,
                      !endsWithContinuationCue(prevWithoutTrailingComma),
                      !isAllCapsLatin(prevTrim),
                      prevTrim.count <= 16,
                      prevTrim.split(whereSeparator: \.isWhitespace).count <= 2,
                      pb.width < blockMaxWidth * 0.48
            {
                // Short speaker / addressee heading line inside a dialogue box (e.g. "Sir COO" / "Sir COO,").
                separator = "\n"
            } else if let firstCurr = currTrim.unicodeScalars.first,
                      (firstCurr == "「" || firstCurr == "『" || firstCurr == "—")
            {
                separator = "\n"
            } else if !currLowerCont, (cb.minX - pb.minX) >= maxH * 1.35 {
                separator = "\n"
            } else {
                separator = nil
            }

            if let separator {
                paragraphs.append((lines: currentLines, separatorAfter: separator))
                currentLines = [curr]
            } else {
                currentLines.append(curr)
            }
        }
        paragraphs.append((lines: currentLines, separatorAfter: ""))

        var segments: [RBStructuredTextSegment] = []
        segments.reserveCapacity(paragraphs.count)
        for para in paragraphs {
            guard let first = para.lines.first else { continue }
            var combined = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
            for line in para.lines.dropFirst() {
                combined = joinFragments(combined, line.text, sameLine: false)
            }
            if let extracted = extractLeadingMarker(combined) {
                segments.append(
                    RBStructuredTextSegment(
                        leadingMarker: extracted.marker,
                        text: extracted.body,
                        trailingSeparator: para.separatorAfter
                    )
                )
            } else {
                segments.append(
                    RBStructuredTextSegment(
                        leadingMarker: "",
                        text: combined,
                        trailingSeparator: para.separatorAfter
                    )
                )
            }
        }
        return segments
    }

    private static func inferTextAlignment(
        ordered: [RBRecognizedLine],
        unionBox: CGRect
    ) -> RBTranslationTextAlignment {
        if ordered.count <= 1 {
            if unionBox.width <= 0.68 && abs(unionBox.midX - 0.5) <= 0.065 {
                return .center
            }
            if unionBox.maxX >= 0.88 && unionBox.width <= 0.35 {
                return .trailing
            }
            return .leading
        }

        let minXs = ordered.map(\.screenNormalizedBox.minX)
        let midXs = ordered.map(\.screenNormalizedBox.midX)
        let maxXs = ordered.map(\.screenNormalizedBox.maxX)
        let leftSpread = (minXs.max() ?? 0) - (minXs.min() ?? 0)
        let centerSpread = (midXs.max() ?? 0) - (midXs.min() ?? 0)
        let rightSpread = (maxXs.max() ?? 0) - (maxXs.min() ?? 0)

        if centerSpread <= 0.035 && leftSpread > 0.025 && rightSpread > 0.025 {
            return .center
        }
        if rightSpread <= 0.025 && leftSpread > 0.04 {
            return .trailing
        }
        return .leading
    }

    private static func shouldJoinSameRow(_ left: RBRecognizedLine, _ right: RBRecognizedLine) -> Bool {
        let lb = left.screenNormalizedBox
        let rb = right.screenNormalizedBox
        let minH = min(lb.height, rb.height)
        let maxH = max(lb.height, rb.height)
        let avgH = (lb.height + rb.height) * 0.5
        guard minH > 0, maxH / minH <= 1.85 else { return false }

        // Never glue a second-column bulleted/cursor menu option onto the first column.
        if extractLeadingMarker(right.text) != nil {
            return false
        }

        // Vertical overlap must be substantial OR share the same baseline (common when a lowercase
        // fragment like "be above" sits beside capitalized "You must").
        let overlapY = min(lb.maxY, rb.maxY) - max(lb.minY, rb.minY)
        let sameBaseline = overlapY >= minH * 0.25 && abs(lb.maxY - rb.maxY) <= maxH * 0.30
        guard overlapY >= minH * 0.45 || sameBaseline else { return false }

        // Horizontal gap must represent normal word spacing, not two distant columns or stat values.
        let gapX = rb.minX - lb.maxX
        let maxWordGap: CGFloat
        if isPureNumericOrCounter(right.text) {
            maxWordGap = max(minH * 0.90, 0.020)
        } else {
            maxWordGap = min(0.062, max(avgH * 1.45, 0.036))
        }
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

        // Never collapse discrete menu options, title/copyright rows, or tabular stats into prose.
        if shouldStaySeparateStructurally(
            previousLine: previousLine,
            nextLine: nextLine,
            verticalGap: verticalGap,
            maxH: maxH
        ) {
            return false
        }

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
