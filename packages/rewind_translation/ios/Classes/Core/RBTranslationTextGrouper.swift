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

        // Leading comma or semicolon glued directly to or separated by a space from a short word
        // (",Oros", ", Oros", ";foo") or standalone trailing-hyphen/dot watermark fragments ("Super-", "NIVEAU-.") are OCR noise.
        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        if RBTranslationVisionEngine.hasLeadingStrayPunctuationPhrase(trimmed) {
            return true
        }
        if tokens.count == 1 && trimmed.hasSuffix("-") && !trimmed.hasSuffix("--") {
            return true
        }
        if tokens.count <= 3 && (trimmed.hasSuffix("-.") || trimmed.hasSuffix(".-")) {
            return true
        }

        // Dense semicolon/asterisk/bullet OCR garbage inside short labels ("Langue;; ; ;;", "Language;; ; '*", "CK : i•••'I").
        if trimmed.count <= 32 {
            let heavyArtifactCount = trimmed.filter { $0 == ";" || $0 == "*" || $0 == "•" }.count
            if heavyArtifactCount >= 3 {
                return true
            }
            if heavyArtifactCount >= 2 && trimmed.contains("'") {
                return true
            }
        }

        // Slash-corrupted HUD counters ("1e0/0c0") or long altered score numbers ("o00000001000t",
        // "HIGK-CDIIE OOOOOOOOTOOOI_") where lowercase/underscore letters are glued onto 0/O score digits.
        for tok in tokens {
            let s = String(tok).trimmingCharacters(in: CharacterSet(charactersIn: ".,!?'\"()"))
            if s.contains("/") && RBTranslationVisionEngine.hasLowercaseDigitCorruption(s) {
                return true
            }
            let digitsInTok = s.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
            if digitsInTok >= 4 && RBTranslationVisionEngine.hasLowercaseDigitCorruption(s) {
                return true
            }
            var zeroORun = 0
            var maxZeroORun = 0
            for ch in s {
                if ch == "O" || ch == "o" || ch == "0" {
                    zeroORun += 1
                    if zeroORun > maxZeroORun { maxZeroORun = zeroORun }
                } else {
                    zeroORun = 0
                }
            }
            if maxZeroORun >= 5 && s.contains(where: { ($0.isLetter && $0 != "O" && $0 != "o") || $0 == "_" }) {
                return true
            }
        }

        // Check tokens for digits or stray punctuation strictly sandwiched between Latin letters
        // (e.g. "oe00le", "wi11", "Pekindv\"i"), while allowing normal game terms like "3DS", "PS2",
        // "Lv12", "1st", "R2D2", or "TIP:Hold".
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

    /// Privacy-safe numeric diagnostics emitted by `groupDetailed(lines:options:)`.
    public struct GroupingDiagnostics: Sendable, Equatable {
        public var rejectedHUD: Int = 0
        public var rejectedLowQuality: Int = 0
        public var mergedCount: Int = 0
        public var menuItemsSeparated: Int = 0

        public init(
            rejectedHUD: Int = 0,
            rejectedLowQuality: Int = 0,
            mergedCount: Int = 0,
            menuItemsSeparated: Int = 0
        ) {
            self.rejectedHUD = rejectedHUD
            self.rejectedLowQuality = rejectedLowQuality
            self.mergedCount = mergedCount
            self.menuItemsSeparated = menuItemsSeparated
        }
    }

    private static let copyrightStubKeywords: Set<String> = [
        "all", "copyright", "rights", "reserved", "licensed", "licence", "license", "trademark", "registered",
    ]

    private static let legalFooterKeywords: Set<String> = [
        "copyright", "rights", "reserved", "licensed", "licence", "license",
        "trademark", "registered", "inc", "corp", "ltd",
    ]

    /// Detects bottom-of-screen legal/copyright footers, licensing notices, and fragmentary copyright stubs
    /// (e.g. `"ALL"`, `"BY NINTENDO"`, `"ALL RIGHTS RESERVED"`, `"COPYRIGHT 1990 ENIX/QUINTET"`,
    /// `"LICENSED BY NINTENDO"`, `"Licensed by Sony Computer Entertainment Europe"`, `"© 1995 ..."`)
    /// so BIOS/title-screen legal boilerplate never flickers as garbled overlays, while strictly
    /// preserving normal mixed-case dialogue sentences.
    public static func isFragmentaryCopyrightStub(_ raw: String, screenBox: CGRect) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 96 else { return false }
        // Never suppress exclamatory or interrogative dialogue sentences.
        if trimmed.hasSuffix("?") || trimmed.hasSuffix("!") {
            return false
        }

        let lowerFull = trimmed.lowercased()
        let hasLegalSymbol = trimmed.contains("©")
            || trimmed.contains("®")
            || trimmed.contains("™")
            || lowerFull.contains("(c)")
        let hasExplicitLicensePhrase = lowerFull.contains("licensed by")
            || lowerFull.contains("all rights reserved")
            || lowerFull.contains("trademark of")
            || lowerFull.contains("published by")
            || lowerFull.contains("developed by")
            || lowerFull.contains("computer entertainment")
        let minAllowedY: CGFloat = (hasLegalSymbol || hasExplicitLicensePhrase) ? 0.56 : 0.72
        guard screenBox.minY >= minAllowedY else { return false }

        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace)
        let tokens = rawTokens.map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".,©®™()[]/:;-")).lowercased()
        }.filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return false }

        var upperASCII = 0
        var totalASCII = 0
        for ch in trimmed where ch.isLetter && ch.isASCII {
            totalASCII += 1
            if ch.isUppercase { upperASCII += 1 }
        }
        let isMostlyUpper = totalASCII >= 2 && (Double(upperASCII) / Double(totalASCII)) >= 0.65
        let hasYear = tokens.contains {
            $0.count == 4 && ($0.hasPrefix("19") || $0.hasPrefix("20")) && $0.allSatisfy(\.isNumber)
        }

        if hasLegalSymbol || hasExplicitLicensePhrase {
            return true
        }

        // 1. Short 1-2 token stubs ("ALL", "COPYRIGHT", "RIGHTS RESERVED", "LICENSED BY", "BY NINTENDO").
        if tokens.count == 1 {
            return copyrightStubKeywords.contains(tokens[0])
        }
        if tokens.count == 2 {
            let hasStubWord = tokens.contains { copyrightStubKeywords.contains($0) }
            if hasStubWord {
                let secondIsYearOrConnector = tokens[1].allSatisfy(\.isNumber)
                    || tokens[1] == "by"
                    || copyrightStubKeywords.contains(tokens[1])
                if secondIsYearOrConnector {
                    return true
                }
            }
            if tokens[0] == "by", isMostlyUpper, screenBox.minY >= 0.75 {
                return true
            }
        }

        // 2. Full bottom-margin legal/copyright notices ("ALL RIGHTS RESERVED", "COPYRIGHT 1990 ...",
        //    "LICENSED BY NINTENDO", or OCR-corrupted variants like "ALL TRIPS RIGHTS RESERVED" / "Right tute reserved").
        if tokens.count <= 10 {
            if tokens.contains("copyright") && (isMostlyUpper || hasYear || tokens.count <= 5) {
                return true
            }
            if (tokens.contains("licensed") || tokens.contains("trademark"))
                && (isMostlyUpper || tokens.contains("by") || tokens.count <= 6)
            {
                return true
            }
            if tokens.contains("reserved") {
                if isMostlyUpper {
                    return true
                }
                if tokens.count <= 4
                    && (tokens.contains("all") || tokens.contains("rights") || tokens.contains("right"))
                {
                    return true
                }
            }
            let legalCount = tokens.filter { legalFooterKeywords.contains($0) }.count
            if legalCount >= 2 && (isMostlyUpper || hasYear) {
                return true
            }
        }

        return false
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

    private static let hudMenuCompanionAllowlist: Set<String> = [
        "select", "map", "menu", "mode", "attack", "rush", "options", "status",
        "log", "new", "end", "yes", "no", "run", "fly", "use", "buy", "job", "key", "set",
    ]

    private static let standaloneHonorifics: Set<String> = [
        "sir", "lord", "lady", "master", "mistress", "king", "queen", "prince", "princess",
        "captain", "general", "commander", "chief", "elder",
        "mr", "mr.", "mrs", "mrs.", "ms", "ms.", "miss", "dr", "dr.", "prof", "prof.",
    ]

    /// Splits a standalone `<Honorific> <ALL-CAPS NAME>[punct]` segment (e.g. `"Sir COO"`, `"Lord ACE,"`,
    /// `"Master CLOUD"`) so neural translation translates only the honorific (`"Sir"` -> `"Monsieur"`)
    /// and re-attaches the player/character name verbatim instead of expanding acronyms (`"COO"` ->
    /// `"directeur de l'exploitation"`).
    public static func splitHonorificAndAllCapsName(
        _ raw: String
    ) -> (honorific: String, name: String, trailingPunctuation: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return nil }
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count == 2 else { return nil }

        let honorific = parts[0]
        guard standaloneHonorifics.contains(honorific.lowercased()) else { return nil }

        var rawName = parts[1]
        var trailingPunct = ""
        while let last = rawName.last, ",.!?:;…".contains(last) {
            trailingPunct.insert(last, at: trailingPunct.startIndex)
            rawName.removeLast()
        }
        guard rawName.count >= 2 && rawName.count <= 8 else { return nil }
        guard rawName.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }) else {
            return nil
        }
        return (honorific: honorific, name: rawName, trailingPunctuation: trailingPunct)
    }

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

        // 1. Explicit HUD bracket / pipe / repeated-gauge / noisy slash-fraction / RewindBox JIT toast artifacts.
        if !hasCJK {
            if trimmed.contains("[") || trimmed.contains("]") || trimmed.contains("|") {
                return true
            }
            if trimmed.contains("III") || trimmed.contains("lll") || trimmed.contains("0000") || trimmed.contains("OOOO") {
                return true
            }
            // Noisy HUD fraction counters inside top/bottom HUD band ("020/020", "1e0/0c0", "1e0/0c0 as").
            if rawTokens.contains(where: { tok in
                let c = tok.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;()[]{}<>\"'"))
                guard c.contains("/"), c.count <= 11 else { return false }
                let digits = c.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
                return digits >= 2
            }) {
                return true
            }
            // Defensive filter against RewindBox emulator/JIT diagnostic banners ("JIT activé · Mupen64Plus-Next (dynarec)").
            let lowerTrimmed = trimmed.lowercased()
            if lowerTrimmed.contains("dynarec")
                || lowerTrimmed.contains("mupen64")
                || lowerTrimmed.contains("snes9x")
                || lowerTrimmed.contains("jit activ")
                || lowerTrimmed.contains("jit enabled")
            {
                return true
            }
        }

        // Preserve explicit top-bar navigation buttons & mode headers ("◀◀ BACK", "44 BACK", "44BACK",
        // "4 4 BACK", "II BACK", "1 Player Game", "1P Mode", "Player Select", "Mode Select") even in the top strip.
        let navButtonWords: Set<String> = ["back", "return", "exit", "cancel", "close", "skip", "next", "prev"]
        if stripNavArrowPrefix(trimmed, allowedNavWords: navButtonWords) != nil {
            return false
        }
        let lowerForModeHeader = trimmed.lowercased()
        if (lowerForModeHeader.contains("player game")
            || lowerForModeHeader.contains("playergame")
            || lowerForModeHeader.contains("player mode")
            || lowerForModeHeader == "1p mode"
            || lowerForModeHeader == "vs mode"
            || lowerForModeHeader == "mode select")
            && !lowerForModeHeader.contains("score")
            && !lowerForModeHeader.contains("time")
        {
            return false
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
        var longMixedCaseProseWords = 0
        var shortLowerTailCount = 0
        var shortAllCapsCount = 0
        var gluedAllCapsCount = 0
        var meaningfulTokenCount = 0

        let gaugeGlyphSet = CharacterSet(charactersIn: "Il1|T!i0Oo")

        for rawTok in rawTokens {
            let clean = rawTok.trimmingCharacters(in: stripChars)
            guard !clean.isEmpty else { continue }
            meaningfulTokenCount += 1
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
            } else if asciiLetters.contains(where: \.isLowercase) {
                if inTopHUDBand && overlayBox.maxY <= 0.15 && isLikelyGaugeBarNoiseWord(lower) {
                    shortLowerTailCount += 1
                } else if clean.count <= 3 && !hudMenuCompanionAllowlist.contains(lower) {
                    shortLowerTailCount += 1
                } else if clean.count >= 3 {
                    longMixedCaseProseWords += 1
                }
            }
        }

        let effectiveTokenCount = max(1, meaningfulTokenCount)
        let mixedCaseProseWords = longMixedCaseProseWords + shortLowerTailCount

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

        // 4. Pure HUD-label lines even without digits (e.g. "PLAYER", "PLAYER ! ! !", "PLAYER did",
        //    "PLAYER dul", "ACT.", "CACTJ PLAYER ODI", "ACTOR PLAYER", "PLAYER OR", "JIT off") while keeping
        //    legitimate menu headers like "Player Select", "Stage Select", "World Map", "Time Attack",
        //    "To Move", "Fight", "Master's Status".
        if hudKeywordCount >= 1 {
            if hasCJK && hudKeywordCount == effectiveTokenCount {
                return true
            }
            if !hasCJK && longMixedCaseProseWords == 0 {
                if hudKeywordCount + pairedNoiseCount == effectiveTokenCount {
                    return true
                }
                // HUD keyword followed by 1-2 short OCR gauge-bar noise tails ("PLAYER did", "PLAYER dul",
                // "PLAYER or") inside the top HUD strip, never touching menu words like "WORLD MAP".
                if inTopHUDBand && overlayBox.maxY <= 0.16
                    && shortLowerTailCount >= 1 && shortLowerTailCount <= 2
                    && hudKeywordCount + pairedNoiseCount + shortLowerTailCount == effectiveTokenCount
                {
                    return true
                }
                // Single HUD keyword paired with a tiny 1-2 letter OCR tail (e.g. "PLAYER OR" / "PLAYER OU").
                if effectiveTokenCount <= 2 && shortLowerTailCount == 0,
                   rawTokens.contains(where: {
                       let c = $0.trimmingCharacters(in: stripChars)
                       return !c.isEmpty && c.count <= 2
                   })
                {
                    return true
                }
                // Compact corner HUD badge (e.g. "FILLMORE ANGEL" in top-left corner).
                if inTopHUDBand && overlayBox.maxY <= 0.13 && overlayBox.width <= 0.46
                    && effectiveTokenCount <= 3
                    && shortLowerTailCount == 0
                    && hudKeywordCount + pairedNoiseCount + shortAllCapsCount == effectiveTokenCount
                    && !rawTokens.contains(where: { hudMenuCompanionAllowlist.contains($0.trimmingCharacters(in: stripChars).lowercased()) })
                {
                    return true
                }
            }
        }

        // 5. Low-confidence non-prose HUD noise in the top corner HUD band.
        //    Only reject when the text actually carries HUD/noise characteristics (digits, symbols,
        //    ALL-CAPS, or very low confidence < 0.45) so clean mixed-case top-right menu headers
        //    ("To Move", "Fight", "Log", "Speed") are never dropped.
        if inTopHUDBand && overlayBox.maxY <= 0.14 && overlayBox.width <= 0.46
            && !hasCJK && trimmed.count <= 32 && averageConfidence < 0.62 && mixedCaseProseWords <= 1
            && !(startsWithDialogueSpeakerPrefix(trimmed) && digitCount == 0 && hudKeywordCount == 0)
        {
            let isCleanMixedCaseWord = digitCount == 0
                && !trimmed.contains(where: { "[]|/:;=-_*#".contains($0) })
                && trimmed.contains(where: \.isLowercase)
                && averageConfidence >= 0.45
            if !isCleanMixedCaseWord {
                return true
            }
        }

        return false
    }

    private static func isLikelyGaugeBarNoiseWord(_ cleanLower: String) -> Bool {
        guard cleanLower.count >= 4, cleanLower.count <= 10 else { return false }
        guard !hudMenuCompanionAllowlist.contains(cleanLower) else { return false }
        guard cleanLower.allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase }) else { return false }
        let distinct = Set(cleanLower)
        if distinct.count <= 2 {
            return true
        }
        return distinct.count <= 3 && cleanLower.allSatisfy { "ilmnuvr".contains($0) }
    }

    private static let navArrowNoiseTokens: Set<String> = [
        "44", "4", "ii", "11", "aa", "<<", ">>", "<", ">",
    ]

    private static func isNavArrowNoiseToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;()[]{}<>◀◄▶►«»\"' "))
        if trimmed.isEmpty {
            return true
        }
        return navArrowNoiseTokens.contains(trimmed.lowercased())
    }

    /// Strips 1-token glued (`"44BACK"`, `"<BACK"`, `"◀◀BACK"`), 2-token (`"44 BACK"`, `"II BACK"`,
    /// `"11 BACK"`, `"AA BACK"`), or 3-token (`"4 4 BACK"`, `"◀ ◀ BACK"`) navigation arrow artifacts
    /// from top-bar buttons so `"BACK"` translates cleanly to `"Retour"`.
    private static func stripNavArrowPrefix(_ raw: String, allowedNavWords: Set<String>) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let trimPunct = CharacterSet(charactersIn: ".,!?;()[]{}<>◀◄▶►«»\"'")
        if parts.count == 1 {
            let token = parts[0]
            let lower = token.lowercased()
            let directClean = token.trimmingCharacters(in: trimPunct)
            if allowedNavWords.contains(directClean.lowercased()) {
                return directClean
            }
            for nav in allowedNavWords where lower.hasSuffix(nav) && token.count > nav.count {
                let prefix = String(token.dropLast(nav.count))
                if isNavArrowNoiseToken(prefix) {
                    return String(token.suffix(nav.count))
                }
            }
            return nil
        }
        if parts.count == 2 || parts.count == 3 {
            let lastClean = parts[parts.count - 1].trimmingCharacters(in: trimPunct)
            guard allowedNavWords.contains(lastClean.lowercased()) else { return nil }
            let allPrefixesValid = parts.dropLast().allSatisfy { isNavArrowNoiseToken($0) }
            return allPrefixesValid ? lastClean : nil
        }
        return nil
    }

    private static func isMultiplierOrPlayerBadge(_ token: String) -> Bool {
        let chars = Array(token)
        guard chars.count >= 2 && chars.count <= 5 else { return false }
        let first = chars[0]
        if (first == "x" || first == "X" || first == "×"), chars.count <= 4 {
            return chars.dropFirst().allSatisfy(\.isNumber)
        }
        // Single sprite/heart glyph misread right before multiplier (e.g. "Vx03", "Ox03", "9x02").
        if chars.count >= 3 && chars.count <= 4,
           (chars[1] == "x" || chars[1] == "X" || chars[1] == "×"),
           chars.dropFirst(2).allSatisfy(\.isNumber)
        {
            return true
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

    private static let nonTranslatableStandaloneTokens: Set<String> = [
        "1p", "2p", "3p", "4p", "p1", "p2", "p3", "p4", "vs", "ok", "ko", "k.o",
        "hp", "mp", "sp", "ep", "xp", "exp", "lv", "lvl", "max", "min",
        "fps", "hd", "sd", "tv", "pc", "cpu", "gpu", "ram", "rom",
        "bgm", "sfx", "hud", "ui", "ai", "tm", "sm",
    ]

    /// Returns true for standalone hardware/stat/player acronyms (`1P`, `OK`, `HP`, `K.O.`) that
    /// should never trigger an Apple Translation batch call when isolated as their own segment.
    public static func isNonTranslatableStandaloneToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".:!?()[]{}<>•▶► "))
        guard !trimmed.isEmpty, trimmed.count <= 8 else { return false }
        return nonTranslatableStandaloneTokens.contains(trimmed.lowercased())
    }

    private static let sessionNameExcludedUppercase: Set<String> = [
        "OK", "HP", "MP", "SP", "EP", "XP", "EXP", "LV", "VS", "KO", "TM", "SM",
        "PC", "TV", "UI", "HUD", "AI", "FPS", "BGM", "SFX", "RAM", "ROM", "CPU", "GPU",
        "HD", "SD", "NES", "SNES", "N64", "GBA", "GBC", "NDS", "3DS", "PSP", "PS1", "PS2", "PS3",
        "START", "SELECT", "HOME", "PLUS", "MINUS", "CTRL", "ALT", "TAB", "ESC",
        "ON", "OFF", "NO", "YES", "ALL", "NOT", "NOW", "NEW", "END", "THE", "AND", "FOR", "BUT", "OUT",
        "OR", "IN", "TO", "OF", "AS", "AT", "BY", "IF", "IS", "IT", "BE", "DO", "GO", "SO", "UP", "MY", "WE", "HE", "ME", "US",
        "ONE", "TWO", "USA", "EUR", "JPN", "PAL", "NTSC",
    ]

    /// Extracts `<Honorific> <2..8 UPPERCASE ASCII NAME>` occurrences inside multi-word sentences
    /// (e.g. `"Thank you, Sir COO!"` -> `["COO"]`) so player/character names stay shielded later in the session.
    public static func extractInlineHonorificAllCapsNames(from text: String) -> [String] {
        let rawWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard rawWords.count >= 2 else { return [] }
        var found: [String] = []
        for i in 0..<(rawWords.count - 1) {
            let h = splitWordPunctuation(rawWords[i]).core.lowercased()
            guard standaloneHonorifics.contains(h) || standaloneHonorifics.contains("\(h).") else {
                continue
            }
            let cand = splitWordPunctuation(rawWords[i + 1]).core
            guard cand.count >= 2 && cand.count <= 8,
                  cand.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }),
                  !sessionNameExcludedUppercase.contains(cand)
            else {
                continue
            }
            if !found.contains(cand) {
                found.append(cand)
            }
        }
        return found
    }

    /// Protects previously confirmed ALL-CAPS player/character names inside multi-word prose sentences
    /// (e.g. `"COO, restore peace!"`) using opaque placeholders restored by `restoreProtectedButtonTokens`.
    public static func protectSessionProperNames(
        _ text: String,
        protectedNames: Set<String>,
        existingTokens: [(placeholder: String, original: String)] = []
    ) -> (query: String, tokens: [(placeholder: String, original: String)]) {
        guard !protectedNames.isEmpty else { return (text, existingTokens) }
        let rawWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard rawWords.count >= 2 else { return (text, existingTokens) }

        var tokens = existingTokens
        var assignedByName: [String: String] = [:]
        var nextIndex = 0
        var changed = false

        let rebuilt: [String] = rawWords.map { rawWord in
            let parts = splitWordPunctuation(rawWord)
            let core = parts.core
            guard !core.isEmpty,
                  core.count >= 2 && core.count <= 10,
                  core.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }),
                  protectedNames.contains(core),
                  !sessionNameExcludedUppercase.contains(core)
            else {
                return rawWord
            }
            let placeholder: String
            if let existing = assignedByName[core] {
                placeholder = existing
            } else {
                placeholder = "QNAME\(nextIndex)Q"
                nextIndex += 1
                assignedByName[core] = placeholder
                tokens.append((placeholder: placeholder, original: core))
            }
            changed = true
            return "\(parts.leading)\(placeholder)\(parts.trailing)"
        }

        guard changed else { return (text, existingTokens) }
        return (rebuilt.joined(separator: " "), tokens)
    }

    private static let excludedTitleCaseSessionNouns: Set<String> = [
        "king", "queen", "prince", "princess", "crew", "captain", "soldier", "soldiers", "guard", "guards",
        "knight", "knights", "elder", "merchant", "villager", "narrator", "voice", "stranger", "priest",
        "monk", "wizard", "mage", "innkeeper", "shopkeeper", "man", "woman", "boy", "girl", "child",
        "system", "majesty", "highness", "grace", "excellency", "lordship", "ladyship", "honor", "honour",
        "eminence", "sir", "lord", "lady", "master", "mistress", "general", "commander", "chief", "royal",
        "force", "crystal", "crystals", "wing", "wings", "button", "start", "select", "mode", "game",
        "level", "world", "stage", "save", "load", "slot", "memo", "info", "note", "warning", "caution",
        "tip", "hint", "notice", "error", "status", "mission", "objective", "goal", "rule", "rules",
        "control", "controls", "target", "reward", "effect", "description", "summary", "result", "results",
        "item", "items", "quest", "yes", "no", "ok", "back", "option", "options", "data", "menu", "new",
        "continue", "east", "west", "north", "south", "monday", "tuesday", "wednesday", "thursday",
        "friday", "saturday", "sunday", "january", "february", "march", "april", "may", "june", "july",
        "august", "september", "october", "november", "december", "english", "french", "japanese",
        "spanish", "german", "italian", "magic", "fire", "water", "wind", "earth", "ice", "lightning",
        "thunder", "light", "dark", "shadow", "sword", "shield", "armor", "ring", "crown", "throne",
        "castle", "palace", "tower", "temple", "shrine", "village", "town", "city", "kingdom", "empire",
        "forest", "mountain", "cave", "ship", "airship", "dragon", "monster", "monsters", "enemy", "enemies",
        "angel", "demon", "spirit", "hero", "boss", "player", "party", "attack", "defend", "skills",
        "equip", "here", "there", "that", "this", "these", "those", "what", "when", "where", "why", "how",
        "who", "which", "please", "thank", "thanks", "sorry", "wait", "stop", "come", "look", "listen",
        "hello", "good", "well", "very", "much", "more", "most", "some", "many", "such", "each", "every",
        "both", "never", "always", "often", "after", "before", "until", "while", "since", "because",
        "though", "although", "however", "therefore", "forgive", "silence", "dismissed", "alright",
        "dammit", "damnit", "damn", "power", "peace", "truth", "hope", "fate", "destiny", "time", "space",
        "life", "death", "soul", "heart", "mind", "body", "blood", "hand", "hands", "eyes", "name",
        "order", "orders", "story", "chapter", "part", "page", "room", "floor", "door", "gate", "key",
        "red", "blue", "black", "white", "gold", "silver", "iron", "steel", "air", "god", "heaven", "hell",
    ]

    private static let sentenceOpenerProperNounPredecessors: Set<String> = [
        "for", "to", "in", "at", "from", "of", "the", "by", "with", "into", "near",
        "over", "through", "under", "above", "below", "across", "toward", "towards",
    ]

    private static func isCleanTitleCaseProperNounCore(_ core: String) -> Bool {
        guard core.count >= 4 && core.count <= 14,
              let first = core.first,
              first.isASCII && first.isLetter && first.isUppercase,
              core.dropFirst().allSatisfy({ $0.isASCII && $0.isLetter && $0.isLowercase })
        else {
            return false
        }
        return !excludedTitleCaseSessionNouns.contains(core.lowercased())
    }

    private static func stripPossessiveSuffix(_ core: String) -> (stem: String, possessive: String) {
        if core.hasSuffix("'s") || core.hasSuffix("’s") {
            return (String(core.dropLast(2)), String(core.suffix(2)))
        }
        return (core, "")
    }

    /// Extracts confirmed TitleCase proper nouns (character speaker prefixes like `"Baigan:"`, `"Cecil:"`
    /// and mid-sentence capitalized proper names like `"arrive at Baron shortly"`, `"For Baron to prosper"`,
    /// `"The Mysidians"`) so subsequent 1-glyph retro OCR misreads (`"Earon"` -> `"Baron"`, `"Saigan:"` ->
    /// `"Baigan:"`) can be repaired cleanly across the session.
    public static func extractSessionTitleCaseProperNouns(from text: String) -> [String] {
        var found: [String] = []
        for rawLine in text.components(separatedBy: "\n") {
            let words = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { continue }
            for i in words.indices {
                let rawWord = words[i]
                let parts = splitWordPunctuation(rawWord)
                let (stem, _) = stripPossessiveSuffix(parts.core)
                guard isCleanTitleCaseProperNounCore(stem) else { continue }

                let isSpeakerTag = (i == 0)
                    && (parts.trailing.hasPrefix(":") || parts.trailing.hasPrefix("：")
                        || (i + 1 < words.count && (words[i + 1] == ":" || words[i + 1] == "：")))
                if isSpeakerTag {
                    if !found.contains(stem) { found.append(stem) }
                    continue
                }

                guard i > 0 else { continue }
                let prevRaw = words[i - 1]
                if let last = prevRaw.last, ".!?:\n：".contains(last) {
                    continue
                }
                let prevParts = splitWordPunctuation(prevRaw)
                guard !prevParts.core.isEmpty else { continue }
                let prevStartsLower = prevParts.core.first.map { $0.isASCII && $0.isLowercase } ?? false
                let prevStartsSentence = (i == 1)
                    || (i >= 2 && (words[i - 2].last.map { ".!?:：".contains($0) } ?? false))
                let prevIsOpenerCue = prevStartsSentence
                    && sentenceOpenerProperNounPredecessors.contains(prevParts.core.lowercased())
                if prevStartsLower || prevIsOpenerCue {
                    if !found.contains(stem) { found.append(stem) }
                }
            }
        }
        return found
    }

    /// Repairs single-character retro pixel-font OCR misreads on TitleCase proper nouns & speaker tags
    /// (e.g. `"Earon"` -> `"Baron"`, `"Saigan:"` -> `"Baigan:"`) against already-confirmed proper nouns
    /// from the active game session, strictly skipping valid source-language dictionary words.
    public static func repairSessionProperNounOCR(
        _ text: String,
        knownProperNouns: Set<String>,
        isKnownDictionaryWord: (String) -> Bool
    ) -> String {
        guard !knownProperNouns.isEmpty, !text.isEmpty else { return text }
        let lines = text.components(separatedBy: "\n")
        var anyChanged = false
        let repairedLines: [String] = lines.map { line in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return line }
            var lineChanged = false
            let mapped: [String] = words.map { rawWord in
                let parts = splitWordPunctuation(rawWord)
                let (stem, possessive) = stripPossessiveSuffix(parts.core)
                guard isCleanTitleCaseProperNounCore(stem),
                      !knownProperNouns.contains(stem),
                      !isKnownDictionaryWord(stem.lowercased())
                else {
                    return rawWord
                }
                var uniqueMatch: String?
                for known in knownProperNouns {
                    guard RBTranslationGlossary.isSingleConfusableRetroGlyphDiff(stem, known) else {
                        continue
                    }
                    // Require >= 5 letters when repairing the initial capital letter (`Earon` -> `Baron`,
                    // `Saigan` -> `Baigan`) so short 4-letter character names (`Bora`/`Sora`) never collide.
                    if stem.first != known.first && stem.count < 5 {
                        continue
                    }
                    if uniqueMatch != nil {
                        return rawWord
                    }
                    uniqueMatch = known
                }
                guard let replacement = uniqueMatch else { return rawWord }
                lineChanged = true
                return "\(parts.leading)\(replacement)\(possessive)\(parts.trailing)"
            }
            if lineChanged {
                anyChanged = true
                return mapped.joined(separator: " ")
            }
            return line
        }
        return anyChanged ? repairedLines.joined(separator: "\n") : text
    }

    /// Repairs retro pixel-font `Y -> T` / `F` / `P` / `V` OCR confusions immediately before royal/formal
    /// honorifics (`"Tour Majesty"` -> `"Your Majesty"`, `"Four Highness"` -> `"Your Highness"`), which
    /// evade dictionary spell-check because `"Tour"` / `"Four"` / `"Pour"` are valid English words.
    public static func repairRetroHonorificPossessiveArtifacts(_ raw: String) -> String {
        guard let rx = try? NSRegularExpression(
            pattern: #"\b(Tour|Four|Pour|Vour|Yoor|Toor|tour|four|pour|vour|yoor|toor|TOUR|FOUR|POUR|VOUR)\s+(Majesty|Highness|Grace|Excellency|Lordship|Ladyship|Honor|Honour|Eminence|MAJESTY|HIGHNESS|GRACE|EXCELLENCY|LORDSHIP|LADYSHIP|HONOR|HONOUR|EMINENCE)\b"#
        ) else {
            return raw
        }
        let ns = raw as NSString
        let matches = rx.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }
        var out = raw
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3 else { continue }
            let firstWord = ns.substring(with: match.range(at: 1))
            let honorific = ns.substring(with: match.range(at: 2))
            let repairedPossessive: String
            if firstWord.allSatisfy({ !$0.isLetter || $0.isUppercase }) {
                repairedPossessive = "YOUR"
            } else if firstWord.first?.isUppercase == true {
                repairedPossessive = "Your"
            } else {
                repairedPossessive = "your"
            }
            out = (out as NSString).replacingCharacters(in: match.range, with: "\(repairedPossessive) \(honorific)")
        }
        return out
    }

    /// Normalizes colloquial single-token interjections (`"Dammit"` / `"Damnit"` -> `"Damn it"`) so
    /// on-device spell-check does not misclassify them as OCR gibberish and Apple Translation renders
    /// them naturally instead of dropping or skipping the speaker line.
    public static func normalizeColloquialInterjections(_ raw: String) -> String {
        guard let rx = try? NSRegularExpression(
            pattern: #"\b(Dammit|Damnit|dammit|damnit|DAMMIT|DAMNIT)\b"#
        ) else {
            return raw
        }
        let ns = raw as NSString
        let matches = rx.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }
        var out = raw
        for match in matches.reversed() {
            let token = ns.substring(with: match.range)
            let replacement: String
            if token.allSatisfy({ !$0.isLetter || $0.isUppercase }) {
                replacement = "DAMN IT"
            } else if token.first?.isUppercase == true {
                replacement = "Damn it"
            } else {
                replacement = "damn it"
            }
            out = (out as NSString).replacingCharacters(in: match.range, with: replacement)
        }
        return out
    }

    /// Repairs common retro pixel-font apostrophe misreads where `!` (often followed by a stray space or
    /// uppercase contraction suffix) replaces `'` inside English contractions (`don! t` -> `don't`,
    /// `wouldn! T` -> `wouldn't`, `we! ve` -> `we've`, `you! re` -> `you're`, `that! s` -> `that's`),
    /// while leaving genuine exclamation sentences (`Captain! That's enough!`) untouched.
    public static func repairRetroContractionBangArtifacts(_ raw: String) -> String {
        guard raw.contains("!") else { return raw }
        var text = raw
        // Negative contractions: `don! t`, `wouldn! T`, `can! t`, `won! t`, etc.
        if let negRegex = try? NSRegularExpression(
            pattern: #"(\b[A-Za-z]*[nN])!\s*([tT])(?=$|[\s.,;:?!])"#
        ) {
            let ns = text as NSString
            let matches = negRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3 else { continue }
                let stemRange = match.range(at: 1)
                let suffixRange = match.range(at: 2)
                let stem = ns.substring(with: stemRange)
                let suffixRaw = ns.substring(with: suffixRange)
                let isAllCapsStem = stem.count >= 2 && stem.allSatisfy { !$0.isLetter || $0.isUppercase }
                let suffix = isAllCapsStem ? suffixRaw.uppercased() : suffixRaw.lowercased()
                text = (text as NSString).replacingCharacters(in: match.range, with: "\(stem)'\(suffix)")
            }
        }
        // Pronoun / auxiliary contractions: `we! ve`, `you! re`, `they! ll`, `I! m`, `that! s`, `who! d`.
        if let pronRegex = try? NSRegularExpression(
            pattern: #"(?i)\b(I|we|you|they|he|she|it|that|what|who|where|when|why|how|there|here|let|someone|everyone|anyone|nobody|nothing|everything|something)\s*!\s*(ve|re|ll|s|m|d)(?=$|[\s.,;:?!])"#
        ) {
            let ns = text as NSString
            let matches = pronRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3 else { continue }
                let stem = ns.substring(with: match.range(at: 1))
                let suffixRaw = ns.substring(with: match.range(at: 2))
                // Preserve real exclamation before capitalized multi-letter words if any ambiguity existed;
                // `suffixRaw` here is strictly 1-2 letters (`ve`/`re`/`ll`/`s`/`m`/`d`).
                let isAllCapsStem = stem.count >= 2 && stem.allSatisfy { !$0.isLetter || $0.isUppercase }
                let suffix = isAllCapsStem ? suffixRaw.uppercased() : suffixRaw.lowercased()
                text = (text as NSString).replacingCharacters(in: match.range, with: "\(stem)'\(suffix)")
            }
        }
        return text
    }

    /// Repairs retro pixel-font spaced apostrophe contractions (`I' m` -> `I'm`, `Don' t` -> `Don't`,
    /// `you' ll` -> `you'll`, `we' re` -> `we're`, `that' s` -> `that's`) and pronoun-bound `'11` -> `'ll`
    /// (`you' 11` / `you'11` -> `you'll`, strictly preserving numeric heights like `5'11` and years `'98`)
    /// so fixed-width bitmap fonts never falsely fail spell-check or split contractions across tokens.
    public static func repairRetroSpacedContractions(_ raw: String) -> String {
        guard raw.contains("'") || raw.contains("’") else { return raw }
        var text = raw
        // Negative contractions: `Don' t`, `can' t`, `won' t`, `wouldn' t`, `didn' t`, `isn' t`.
        if let negRegex = try? NSRegularExpression(
            pattern: #"(\b[A-Za-z]*[nN])\s*['’]\s+([tT])(?=$|[\s.,;:?!])"#
        ) {
            let ns = text as NSString
            let matches = negRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3 else { continue }
                let stem = ns.substring(with: match.range(at: 1))
                let suffixRaw = ns.substring(with: match.range(at: 2))
                let isAllCapsStem = stem.count >= 2 && stem.allSatisfy { !$0.isLetter || $0.isUppercase }
                let suffix = isAllCapsStem ? suffixRaw.uppercased() : suffixRaw.lowercased()
                text = (text as NSString).replacingCharacters(in: match.range, with: "\(stem)'\(suffix)")
            }
        }
        // Pronoun / auxiliary spaced contractions: `I' m`, `you' ll`, `we' re`, `I' ve`, `that' s`, `he' d`.
        if let pronRegex = try? NSRegularExpression(
            pattern: #"(?i)\b(I|we|you|they|he|she|it|that|what|who|where|when|why|how|there|here|let|someone|everyone|anyone|nobody|nothing|everything|something)\s*['’]\s+(ve|re|ll|s|m|d)(?=$|[\s.,;:?!])"#
        ) {
            let ns = text as NSString
            let matches = pronRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 3 else { continue }
                let stem = ns.substring(with: match.range(at: 1))
                let suffixRaw = ns.substring(with: match.range(at: 2))
                let isAllCapsStem = stem.count >= 2 && stem.allSatisfy { !$0.isLetter || $0.isUppercase }
                let suffix = isAllCapsStem ? suffixRaw.uppercased() : suffixRaw.lowercased()
                text = (text as NSString).replacingCharacters(in: match.range, with: "\(stem)'\(suffix)")
            }
        }
        // Retro pixel-font `ll` misread as `11` directly after an English pronoun apostrophe (`you' 11` -> `you'll`).
        if let llDigitRegex = try? NSRegularExpression(
            pattern: #"(?i)\b(I|we|you|they|he|she|it|that|who|there)\s*['’]\s*11(?=$|[\s.,;:?!])"#
        ) {
            let ns = text as NSString
            let matches = llDigitRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let stem = ns.substring(with: match.range(at: 1))
                let isAllCapsStem = stem.count >= 2 && stem.allSatisfy { !$0.isLetter || $0.isUppercase }
                let suffix = isAllCapsStem ? "LL" : "ll"
                text = (text as NSString).replacingCharacters(in: match.range, with: "\(stem)'\(suffix)")
            }
        }
        return text
    }

    private static let lowercaseClauseFollowersAfterComma: Set<String> = [
        "who", "which", "that", "where", "when", "while", "but", "and", "or", "nor", "yet", "so",
        "as", "if", "though", "although", "because", "since", "unless", "until", "even", "just",
        "not", "now", "then", "we", "we'll", "we're", "we've", "we'd", "you", "you'll", "you're",
        "you've", "you'd", "they", "they'll", "they're", "he", "she", "it", "it's", "the", "a", "an",
        "to", "of", "in", "on", "at", "for", "from", "with", "without", "about", "into",
        "is", "are", "was", "were", "has", "have", "had", "will", "would", "can", "could",
        "should", "must", "do", "did", "don't", "doesn't", "didn't", "my", "our", "your", "his", "her", "their",
    ]

    private static let preservedLeadingColonLabels: Set<String> = [
        "note", "warning", "caution", "tip", "hint", "notice", "error", "info", "status",
        "mission", "objective", "goal", "rule", "rules", "control", "controls", "target",
        "reward", "effect", "description", "summary", "result", "results", "item", "quest",
    ]

    /// Repairs retro pixel-font commas misread as colons (`:`) inside mixed-case English dialogue
    /// (e.g. `Crew: Captain: we'll arrive`, `orders are orders: but`, `Mysidians: who know`,
    /// `Cecil: Yes: Your Majesty.`, `some: even displeased.`, `Baigan: Forgive me:`) while strictly
    /// preserving leading speaker prefixes (`Baigan: ...`), numeric times/ratios (`12:30`), and
    /// ALL-CAPS key-value labels (`LEVEL: EASY`, `HP: 100`).
    public static func repairRetroCommaAsColonArtifacts(_ raw: String) -> String {
        guard raw.contains(":") else { return raw }
        if raw.contains("\n") {
            return raw.components(separatedBy: "\n").map(repairRetroCommaAsColonArtifacts).joined(separator: "\n")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAllCapsLatin(trimmed), !isTabularStatLine(trimmed) else {
            return raw
        }
        if trimmed.unicodeScalars.contains(where: isCJKScalar) {
            return raw
        }

        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count >= 2 else { return raw }

        // Determine if index 0 is a genuine leading RPG speaker prefix (`Baigan:`, `Crew:`, `King:`)
        // or UI label (`Warning:`, `Tip:`) vs a comma-misread clause starter (`Mysidians: who know...`, `some: even...`).
        let firstWord = words[0]
        var speakerTokenIndex: Int?
        if firstWord.hasSuffix(":") && firstWord.count >= 3 && firstWord.count <= 15 {
            let stem = String(firstWord.dropLast())
            let stemFirstUpper = stem.first.map { $0.isASCII && $0.isLetter && $0.isUppercase } ?? false
            let stemHasLower = stem.dropFirst().contains(where: { $0.isASCII && $0.isLetter && $0.isLowercase })
            let nextClean = words[1].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            let nextStartsLower = nextClean.first.map { $0.isASCII && $0.isLetter && $0.isLowercase } ?? false
            let nextIsClauseFollower = nextStartsLower && lowercaseClauseFollowersAfterComma.contains(nextClean.lowercased())
            if preservedLeadingColonLabels.contains(stem.lowercased()) {
                speakerTokenIndex = 0
            } else if stemFirstUpper && stemHasLower && !nextIsClauseFollower {
                speakerTokenIndex = 0
            }
        } else if words.count >= 3,
                  words[1] == ":",
                  firstWord.count >= 2 && firstWord.count <= 14,
                  firstWord.first.map({ $0.isASCII && $0.isLetter && $0.isUppercase }) == true,
                  firstWord.dropFirst().contains(where: { $0.isASCII && $0.isLetter && $0.isLowercase })
        {
            let nextClean = words[2].trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            let nextStartsLower = nextClean.first.map { $0.isASCII && $0.isLetter && $0.isLowercase } ?? false
            if preservedLeadingColonLabels.contains(firstWord.lowercased())
                || !(nextStartsLower && lowercaseClauseFollowersAfterComma.contains(nextClean.lowercased()))
            {
                speakerTokenIndex = 1
            }
        }

        var resultWords = words
        var sawSentenceTerminatorSinceSpeaker = false
        var changed = false

        for idx in resultWords.indices {
            let tok = resultWords[idx]
            if let spIdx = speakerTokenIndex, idx <= spIdx {
                continue
            }
            if tok.hasSuffix(":") && tok.count >= 2 {
                let stem = String(tok.dropLast())
                let stemAllUpper = isAllCapsLatin(stem)
                let stemHasDigit = stem.contains(where: \.isNumber)
                let isLast = (idx == resultWords.count - 1)
                let nextTok = !isLast ? resultWords[idx + 1] : nil
                let nextHasDigit = nextTok?.contains(where: \.isNumber) ?? false

                if !stemAllUpper && !stemHasDigit && !nextHasDigit {
                    let stemStartsLower = stem.first.map { $0.isASCII && $0.isLetter && $0.isLowercase } ?? false
                    let nextClean = nextTok?.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}")) ?? ""
                    let nextStartsLower = nextClean.first.map { $0.isASCII && $0.isLetter && $0.isLowercase } ?? false
                    let nextStartsLetter = nextClean.first.map { $0.isASCII && $0.isLetter } ?? false

                    let isSecondColonInSpeakerClause = (speakerTokenIndex != nil)
                        && !sawSentenceTerminatorSinceSpeaker
                        && (nextStartsLetter || (isLast && words.count >= 3))
                    let isMidProseCommaToColon = !isLast
                        && nextStartsLower
                        && (stemStartsLower || lowercaseClauseFollowersAfterComma.contains(nextClean.lowercased()) || idx >= 1)
                    let isTrailingProseCommaToColon = isLast
                        && words.count >= 4
                        && (stemStartsLower || words.dropLast().contains(where: { $0.contains(where: \.isLowercase) }))

                    if isSecondColonInSpeakerClause || isMidProseCommaToColon || isTrailingProseCommaToColon {
                        resultWords[idx] = stem + ","
                        changed = true
                    }
                }
            }
            if let last = tok.last, ".!?".contains(last) {
                sawSentenceTerminatorSinceSpeaker = true
            }
        }

        guard changed else { return raw }
        return resultWords.joined(separator: " ")
    }

    /// Normalizes ALL-CAPS Latin retro game strings into natural Sentence Case AND gently separates
    /// tightly kerned mixed-case game numbering (`Bonus2 Practice` -> `Bonus 2 Practice`) before
    /// querying Apple Translation so neural MT stops splitting compound proper nouns (e.g. `FILLMORE` ->
    /// `Fillmore` instead of `REMPLIR PLUS`) or leaving glued menu indices untranslated, while preserving
    /// acronyms (`HP`, `MP`, `OK`, `RPG`, `3DS`, `PS2`, `Lv12`, `III`) and controller buttons (`B`, `X`, `Y`).
    public static func normalizeForTranslation(_ raw: String) -> String {
        let trimmed = normalizeColloquialInterjections(
            repairRetroHonorificPossessiveArtifacts(
                repairRetroCommaAsColonArtifacts(
                    repairRetroSpacedContractions(
                        repairRetroContractionBangArtifacts(raw)
                    )
                )
            )
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if trimmed.unicodeScalars.contains(where: isCJKScalar) {
            var normalizedCJK = trimmed.replacingOccurrences(of: "\u{3000}", with: " ")
            while normalizedCJK.contains("  ") {
                normalizedCJK = normalizedCJK.replacingOccurrences(of: "  ", with: " ")
            }
            return normalizedCJK.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if !isAllCapsLatin(trimmed) {
            return splitGluedGameNumbering(in: normalizeGluedSpeakerColon(trimmed))
        }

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

    private static func normalizeGluedSpeakerColon(_ text: String) -> String {
        guard let colonIdx = text.firstIndex(of: ":") else { return text }
        let prefix = text[..<colonIdx]
        let prefixTrimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard !prefixTrimmed.isEmpty,
              prefixTrimmed.count <= 14,
              prefixTrimmed.filter(\.isLetter).count >= 2,
              !prefixTrimmed.contains(where: { ".!?/\\0123456789".contains($0) })
        else {
            return text
        }
        let afterColon = text.index(after: colonIdx)
        guard afterColon < text.endIndex else { return text }
        let nextChar = text[afterColon]
        guard !nextChar.isWhitespace, nextChar != "/", !nextChar.isNumber else {
            return text
        }
        return "\(text[...colonIdx]) \(text[afterColon...])"
    }

    private static func splitGluedGameNumbering(in text: String) -> String {
        let tokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        var changed = false
        let mapped: [String] = tokens.map { tok in
            let prefix = tok.prefix(while: { $0.isASCII && $0.isLetter })
            guard prefix.count >= 4, prefix.contains(where: \.isLowercase) else { return tok }
            let rest = tok.dropFirst(prefix.count)
            let digits = rest.prefix(while: \.isNumber)
            guard (digits.count == 1 || digits.count == 2), digits.first != "0" else { return tok }
            let tail = rest.dropFirst(digits.count)
            guard tail.isEmpty || tail.allSatisfy({ ".,!?:;".contains($0) }) else { return tok }
            changed = true
            return "\(prefix) \(digits)\(tail)"
        }
        return changed ? mapped.joined(separator: " ") : text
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
        groupDetailed(lines: lines, options: options).blocks
    }

    /// Groups recognized lines and returns privacy-safe numeric diagnostics (rejected HUD/low-quality
    /// regions, merged clusters, and structurally separated menu entries).
    public static func groupDetailed(
        lines: [RBRecognizedLine],
        options: Options = .default
    ) -> (blocks: [RBGroupedTextBlock], diagnostics: GroupingDiagnostics) {
        let byScreenRaw = Dictionary(grouping: lines, by: \.screenIndex)
        var allBlocks: [RBGroupedTextBlock] = []
        var diag = GroupingDiagnostics()

        for screenIndex in byScreenRaw.keys.sorted() {
            guard let rawScreenLines = byScreenRaw[screenIndex], !rawScreenLines.isEmpty else { continue }
            let screenOutputRect = rawScreenLines[0].screenOutputRect
            let screenSourceRect = rawScreenLines[0].screenSourceRect

            // Step 0: sort raw lines using strict horizontal-disjoint visual-row ordering.
            // Allow narrow inline tokens (width >= 0.005) so single-letter button names ("B", "Y", "I")
            // survive to be joined with adjacent words in Step 1.
            var rawFiltered: [RBRecognizedLine] = []
            rawFiltered.reserveCapacity(rawScreenLines.count)
            for line in rawScreenLines {
                let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if line.confidence < options.minimumConfidence {
                    diag.rejectedLowQuality += 1
                    continue
                }
                guard line.screenNormalizedBox.width >= 0.005,
                      line.screenNormalizedBox.height >= 0.008
                else {
                    continue
                }
                rawFiltered.append(line)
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
                    let avgProm = (last.foregroundProminence + line.foregroundProminence) * 0.5
                    mergedHorizontal[mergedHorizontal.count - 1] = RBRecognizedLine(
                        text: combinedText,
                        confidence: avgConf,
                        screenNormalizedBox: combinedBox,
                        screenIndex: screenIndex,
                        screenOutputRect: screenOutputRect,
                        screenSourceRect: screenSourceRect,
                        foregroundProminence: avgProm
                    )
                    diag.mergedCount += 1
                } else {
                    mergedHorizontal.append(line)
                }
            }

            // Step 1b: strip leading chevron/cursor/selector artifacts (`44 BACK`, `- LEVEL :`, `4 EASY >`, isolated `- New Game`, isolated `• Father`).
            let singleDashLeaderCount = mergedHorizontal.reduce(into: 0) { count, line in
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("- ") {
                    count += 1
                }
            }
            let dotBulletLeaders: Set<UnicodeScalar> = ["•", "·", "●", "○"]
            let singleDotBulletLeaderCount = mergedHorizontal.reduce(into: 0) { count, line in
                let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let firstScalar = trimmed.unicodeScalars.first, dotBulletLeaders.contains(firstScalar) {
                    count += 1
                }
            }
            for idx in mergedHorizontal.indices {
                var cleanedLine = stripLeadingNavArrowArtifact(
                    mergedHorizontal[idx].text,
                    screenBox: mergedHorizontal[idx].screenNormalizedBox
                )
                cleanedLine = stripCursorAndSelectorArtifacts(
                    cleanedLine,
                    allowIsolatedDashStrip: singleDashLeaderCount == 1,
                    allowIsolatedDotBulletStrip: singleDotBulletLeaderCount == 1
                )
                cleanedLine = normalizeGluedSpeakerColon(cleanedLine)
                cleanedLine = repairRetroContractionBangArtifacts(cleanedLine)
                cleanedLine = repairRetroSpacedContractions(cleanedLine)
                cleanedLine = repairRetroCommaAsColonArtifacts(cleanedLine)
                cleanedLine = repairRetroHonorificPossessiveArtifacts(cleanedLine)
                cleanedLine = normalizeColloquialInterjections(cleanedLine)
                if cleanedLine != mergedHorizontal[idx].text {
                    let orig = mergedHorizontal[idx]
                    mergedHorizontal[idx] = RBRecognizedLine(
                        text: cleanedLine,
                        confidence: orig.confidence,
                        screenNormalizedBox: orig.screenNormalizedBox,
                        screenIndex: orig.screenIndex,
                        screenOutputRect: orig.screenOutputRect,
                        screenSourceRect: orig.screenSourceRect,
                        foregroundProminence: orig.foregroundProminence,
                        alternativeTexts: orig.alternativeTexts
                    )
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

            // Step 2: filter out virtual keyboard rows, stray fragments inside the detected keyboard grid,
            // player-typed name slots above a keyboard, gameplay HUD strips (evaluated in console screen
            // coordinates so portrait & DS/3DS layouts match landscape), legal/copyright footers, and gibberish.
            var meaningfulLines: [RBRecognizedLine] = []
            var confirmedTopHUDBoxes: [CGRect] = []
            var suppressedLegalFooterBoxes: [CGRect] = []
            meaningfulLines.reserveCapacity(mergedHorizontal.count)
            for line in mergedHorizontal {
                if isVirtualKeyboardText(line.text) {
                    diag.rejectedHUD += 1
                    continue
                }
                if hasVirtualKeyboard {
                    if RBTranslationStabilizer.overlapRatio(line.screenNormalizedBox, expandedKeyboardZone) >= 0.35
                        || isNameEntryInputSlot(line, keyboardBox: keyboardUnion)
                    {
                        diag.rejectedHUD += 1
                        continue
                    }
                }
                if isGameplayHUD(
                    line.text,
                    overlayBox: line.screenNormalizedBox,
                    lineCount: 1,
                    averageConfidence: line.confidence
                ) {
                    if line.screenNormalizedBox.maxY <= 0.155 {
                        confirmedTopHUDBoxes.append(line.screenNormalizedBox)
                    }
                    diag.rejectedHUD += 1
                    continue
                }
                if isFragmentaryCopyrightStub(line.text, screenBox: line.screenNormalizedBox) {
                    suppressedLegalFooterBoxes.append(line.screenNormalizedBox)
                    diag.rejectedHUD += 1
                    continue
                }
                if !isMeaningfulGameText(line.text) {
                    diag.rejectedLowQuality += 1
                    continue
                }
                meaningfulLines.append(line)
            }

            // Step 2b: suppress compact single-word corner HUD hallucinations sitting directly inside an
            // active confirmed top HUD strip (e.g. "[ACT]" misread as "Cactus"/"Milk" right above "PLAYER"
            // or beside "x03 TIME 270"), and ALL-CAPS publisher lines stacked directly beside a suppressed
            // bottom legal footer, without ever touching menus ("To Move", "Fight", "Story mode").
            if !confirmedTopHUDBoxes.isEmpty || !suppressedLegalFooterBoxes.isEmpty {
                meaningfulLines = meaningfulLines.filter { line in
                    let lb = line.screenNormalizedBox
                    let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let words = trimmed.split(whereSeparator: \.isWhitespace)
                    let hasCJK = trimmed.unicodeScalars.contains(where: isCJKScalar)

                    if !confirmedTopHUDBoxes.isEmpty,
                       !hasCJK,
                       words.count == 1,
                       trimmed.count <= 10,
                       lb.maxY <= 0.105,
                       lb.width <= 0.20,
                       lb.height <= 0.075,
                       !rosterDisqualifyingUIWords.contains(trimmed.lowercased()),
                       !["menu", "close", "next", "prev", "pause", "settings"].contains(trimmed.lowercased())
                    {
                        let adjacentToHUD = confirmedTopHUDBoxes.contains { hb in
                            let overlapX = min(lb.maxX, hb.maxX) - max(lb.minX, hb.minX)
                            let stackedAbove = overlapX > 0 && hb.minY >= lb.maxY - 0.01 && (hb.minY - lb.maxY) <= 0.06
                            let overlapY = min(lb.maxY, hb.maxY) - max(lb.minY, hb.minY)
                            let minH = min(lb.height, hb.height)
                            let gapX = max(hb.minX - lb.maxX, lb.minX - hb.maxX)
                            let sameRowAdjacent = minH > 0 && overlapY >= minH * 0.40 && gapX <= 0.14
                            return stackedAbove || sameRowAdjacent
                        }
                        if adjacentToHUD {
                            diag.rejectedHUD += 1
                            return false
                        }
                    }

                    if !suppressedLegalFooterBoxes.isEmpty,
                       !hasCJK,
                       lb.minY >= 0.74,
                       words.count <= 3,
                       extractLeadingMarker(trimmed) == nil,
                       (isAllCapsLatin(trimmed) || trimmed.contains("/"))
                    {
                        let nearLegal = suppressedLegalFooterBoxes.contains { legalBox in
                            abs(lb.midY - legalBox.midY) <= 0.11
                        }
                        if nearLegal {
                            diag.rejectedHUD += 1
                            return false
                        }
                    }
                    return true
                }
            }
            guard !meaningfulLines.isEmpty else { continue }

            // Step 2c: suppress hardware / publisher BIOS boot logo word clusters (e.g. PS1 "SONY" /
            // "COMPUTER" / "ENTERTAINMENT" -> "Ordinateur") when no genuine mixed-case dialogue exists on screen.
            let bootLogoIndices = detectHardwareBootLogoIndices(in: meaningfulLines)
            if !bootLogoIndices.isEmpty {
                diag.rejectedHUD += bootLogoIndices.count
                meaningfulLines = meaningfulLines.enumerated().compactMap { idx, line in
                    bootLogoIndices.contains(idx) ? nil : line
                }
                guard !meaningfulLines.isEmpty else { continue }
            }

            // Step 2.4: Detect 2D character portrait / roster grids (e.g. 2+ stacked rows of >= 3 compact
            // name tiles separated by tall portrait spacing, with no UI command words) so character portraits
            // (Mario, DK, Link, Samus, Yoshi, Kirby, Fox, Pikachu, etc.) are NEVER covered by dark boxes or
            // mistranslated into common nouns ("Lien", "renard"), without any global word blacklist!
            let portraitRosterIndices = detectPortraitRosterGridIndices(in: meaningfulLines)
            if !portraitRosterIndices.isEmpty {
                diag.rejectedHUD += portraitRosterIndices.count
                meaningfulLines = meaningfulLines.enumerated().compactMap { idx, line in
                    portraitRosterIndices.contains(idx) ? nil : line
                }
                guard !meaningfulLines.isEmpty else { continue }
            }

            // Step 2.5: Detect structured vertical and horizontal menu lists (aligned, regularly spaced
            // short options such as "Story mode / Continue / Action mode", "Beginner / Normal / Expert",
            // "Yes / No", or multi-column RPG command bars) BEFORE vertical clustering so menu options
            // are NEVER fused together even when OCR miscases a leading letter or boxes touch slightly.
            let menuMembership = detectDiscreteMenuLists(
                in: meaningfulLines,
                screenIndex: screenIndex
            )
            diag.menuItemsSeparated += menuMembership.count

            // Step 3: cluster vertically adjacent lines into dialogue paragraphs / descriptions
            // without merging discrete menu options, stat rows, separate columns, or leapfrogging lines.
            var clusters: [(lines: [RBRecognizedLine], menuGroupID: String?)] = []
            for (lineIdx, line) in meaningfulLines.enumerated() {
                if let menuGroupID = menuMembership[lineIdx] {
                    clusters.append((lines: [line], menuGroupID: menuGroupID))
                    continue
                }

                var matchedClusterIndex: Int?
                var bestVerticalGap = CGFloat.greatestFiniteMagnitude

                for idx in clusters.indices {
                    // Never merge prose into a discrete menu option.
                    if clusters[idx].menuGroupID != nil {
                        continue
                    }
                    guard let lastInCluster = clusters[idx].lines.last else { continue }
                    let clusterUnion = clusters[idx].lines.reduce(lastInCluster.screenNormalizedBox) {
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
                    if hasInterveningLine(
                        between: lastInCluster.screenNormalizedBox,
                        and: line.screenNormalizedBox,
                        excludingClusterIndex: idx,
                        clusters: clusters.map(\.lines)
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
                    clusters[matchedClusterIndex].lines.append(line)
                    diag.mergedCount += 1
                } else {
                    clusters.append((lines: [line], menuGroupID: nil))
                }
            }

            // Step 3b: resolve genuine overlapping clusters ONLY (never forcibly re-merging vertically
            // stacked discrete menu options or structurally separated rows that merely touch at edges).
            let beforeOverlapCount = clusters.count
            clusters = resolveOverlappingClusters(clusters)
            if clusters.count < beforeOverlapCount {
                diag.mergedCount += (beforeOverlapCount - clusters.count)
            }

            // Step 4: materialize structured blocks preserving paragraph breaks, leading markers,
            // horizontal alignment, quality scores, menu group IDs, and source-buffer ROI boxes.
            let multiLineDialogueBoxes: [CGRect] = clusters.compactMap { entry in
                guard entry.menuGroupID == nil, entry.lines.count >= 2 else { return nil }
                let b = clusterBoundingBox(entry.lines)
                return b.width >= 0.40 ? b : nil
            }
            var screenBlocks: [RBGroupedTextBlock] = []
            for clusterEntry in clusters {
                guard screenBlocks.count < options.maxBlocksPerScreen else { break }
                let ordered = sortLinesInReadingOrder(clusterEntry.lines)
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
                if isVirtualKeyboardText(text) {
                    diag.rejectedHUD += 1
                    continue
                }
                if isLikelyOCRGibberish(text) {
                    diag.rejectedLowQuality += 1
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
                    screenBox: unionBox,
                    isMenuOption: clusterEntry.menuGroupID != nil,
                    activeMultiLineDialogueBoxes: multiLineDialogueBoxes
                ) {
                    if isGameplayHUD(text, overlayBox: unionBox, lineCount: ordered.count, averageConfidence: avgConf) {
                        diag.rejectedHUD += 1
                    } else {
                        diag.rejectedLowQuality += 1
                    }
                    continue
                }
                let alignment = inferTextAlignment(ordered: ordered, unionBox: unionBox)
                let quality = RBTranslationVisionEngine.structuralOCRQualityScore(
                    text: text,
                    confidence: avgConf
                )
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
                    textAlignment: alignment,
                    qualityScore: quality,
                    menuGroupID: clusterEntry.menuGroupID
                )
                screenBlocks.append(block)
            }
            allBlocks.append(contentsOf: screenBlocks)
        }

        return (allBlocks, diag)
    }

    /// Automatically detects discrete vertical and horizontal menu lists (aligned, regularly spaced
    /// short labels, cursor-prefixed choices, or side-by-side command columns) and maps each member's
    /// index in `lines` to a shared `menuGroupID`.
    private static func detectDiscreteMenuLists(
        in lines: [RBRecognizedLine],
        screenIndex: Int
    ) -> [Int: String] {
        guard lines.count >= 2 else { return [:] }

        func isMenuCandidate(_ line: RBRecognizedLine) -> Bool {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 26 else { return false }
            let box = line.screenNormalizedBox
            guard box.width <= 0.46 else { return false }
            if endsWithSentenceTerminator(trimmed) { return false }
            if trimmed.hasSuffix(",") || trimmed.hasSuffix(";") || trimmed.hasSuffix("-") { return false }
            if isTabularStatLine(trimmed) { return false }
            if let lastScalar = trimmed.unicodeScalars.last, cjkContinuationEndScalars.contains(lastScalar) {
                return false
            }
            let body = extractLeadingMarker(trimmed)?.body ?? trimmed
            let words = body.split(whereSeparator: \.isWhitespace)
            guard words.count >= 1 && words.count <= 3 else { return false }
            return true
        }

        var membership: [Int: String] = [:]
        var nextGroup = 0

        // 1. Vertical menu lists: find chains of 2+ vertically stacked aligned menu candidates.
        var visitedVertical = Set<Int>()
        for startIdx in lines.indices {
            guard !visitedVertical.contains(startIdx), isMenuCandidate(lines[startIdx]) else { continue }
            var chain: [Int] = [startIdx]
            var currentIdx = startIdx

            while true {
                let curr = lines[currentIdx]
                let cb = curr.screenNormalizedBox
                var bestNext: Int?
                var bestGap = CGFloat.greatestFiniteMagnitude

                for candIdx in (currentIdx + 1)..<lines.count {
                    guard !visitedVertical.contains(candIdx), isMenuCandidate(lines[candIdx]) else { continue }
                    let cand = lines[candIdx]
                    let nb = cand.screenNormalizedBox
                    let minH = min(cb.height, nb.height)
                    let maxH = max(cb.height, nb.height)
                    guard minH > 0, (maxH / minH) <= 1.75 else { continue }

                    let gap = nb.minY - cb.maxY
                    // Stacked below (allowing up to 25% edge touch on padded retro glyphs, up to 2.2x line height gap).
                    guard gap >= -minH * 0.25, gap <= max(maxH * 2.2, 0.09) else { continue }

                    // Consistent alignment: centered together OR left-aligned together (ignoring leading cursor width).
                    let centeredAligned = abs(cb.midX - nb.midX) <= 0.060
                    let leftAligned = abs(cb.minX - nb.minX) <= 0.048
                    let cursorShiftAligned = (extractLeadingMarker(curr.text) != nil || extractLeadingMarker(cand.text) != nil)
                        && abs(cb.maxX - nb.maxX) <= 0.14
                        && (min(cb.maxX, nb.maxX) - max(cb.minX, nb.minX)) > 0.02
                    guard centeredAligned || leftAligned || cursorShiftAligned else { continue }

                    // Never leapfrog across an intervening prose/wrapped line inside the same horizontal band
                    // (e.g. "Press B Button" / "To enter any letter" / "you select." / "Press Y Button").
                    let envMinX = min(cb.minX, nb.minX)
                    let envMaxX = max(cb.maxX, nb.maxX)
                    let hasInterveningText = lines.indices.contains { otherIdx in
                        guard otherIdx != currentIdx && otherIdx != candIdx else { return false }
                        let ob = lines[otherIdx].screenNormalizedBox
                        let betweenY = ob.midY > cb.maxY - minH * 0.15 && ob.midY < nb.minY + minH * 0.15
                        guard betweenY else { return false }
                        let overlapX = min(envMaxX, ob.maxX) - max(envMinX, ob.minX)
                        return overlapX > 0.02
                    }
                    if hasInterveningText {
                        continue
                    }

                    // Must have similar vertical pitch if chain already has 2+ items.
                    if chain.count >= 2 {
                        let prevPitch = lines[chain[chain.count - 1]].screenNormalizedBox.midY
                            - lines[chain[chain.count - 2]].screenNormalizedBox.midY
                        let nextPitch = nb.midY - cb.midY
                        if prevPitch > 0.01 && abs(nextPitch - prevPitch) > max(prevPitch * 0.55, 0.03) {
                            continue
                        }
                    }

                    if gap < bestGap {
                        bestGap = gap
                        bestNext = candIdx
                    }
                }

                if let nextIdx = bestNext {
                    chain.append(nextIdx)
                    currentIdx = nextIdx
                } else {
                    break
                }
            }

            guard chain.count >= 2 else { continue }

            // Guard against misclassifying a 2-line left-aligned wrapped dialogue (e.g. ALL-CAPS 3-word
            // "HERO AWAKENS NOW" / "SAVE THE KINGDOM" or prose with lowercase continuation inside a wide box).
            let chainLines = chain.map { lines[$0] }
            let allCapsChain = chainLines.allSatisfy { isAllCapsLatin($0.text) }
            let screenCenteredChain = chainLines.allSatisfy { abs($0.screenNormalizedBox.midX - 0.5) <= 0.09 }
            let hasMarker = chainLines.contains { extractLeadingMarker($0.text) != nil }
            let maxWords = chainLines.map {
                (extractLeadingMarker($0.text)?.body ?? $0.text).split(whereSeparator: \.isWhitespace).count
            }.max() ?? 0
            let hasLowercaseContinuation = chainLines.dropFirst().contains {
                startsWithLowercaseContinuation($0.text)
            }

            if chain.count == 2 {
                // Keep 2-line staggered title headers ("Sky Palace / Movement", "Progress / Log",
                // "Message / Speed", "Fight / Monsters") AND tall 2-line compound banner titles
                // ("Mode / Select", "Stage / Select") out of discrete vertical menus so they merge
                // into one idiomatic phrase instead of splitting into 2 tiny offset bubbles.
                if isStaggeredTitlePair(chainLines[0], chainLines[1])
                    || isCompoundTopTitlePair(chainLines[0], chainLines[1])
                {
                    continue
                }
                if allCapsChain && !screenCenteredChain && !hasMarker && maxWords >= 3 {
                    continue
                }
                // A 2-line non-centered pair where line 2 starts lowercase is almost certainly wrapped prose
                // ("You must" / "be above"), whereas a 3+ centered list ("Story mode" / "Continue" / "action mode")
                // is unmistakably a menu even if OCR mis-cased one leading letter!
                if hasLowercaseContinuation && !screenCenteredChain && !hasMarker {
                    continue
                }
                if endsWithContinuationCue(chainLines[0].text) && !hasMarker {
                    continue
                }
            } else {
                // 3+ aligned stacked short items: verify they aren't a wrapped prose paragraph where
                // multiple lines end with prose continuation cues or start lowercase.
                let proseCueCount = chainLines.dropLast().filter { endsWithContinuationCue($0.text) }.count
                let lowercaseStartCount = chainLines.dropFirst().filter { startsWithLowercaseContinuation($0.text) }.count
                if !screenCenteredChain && !hasMarker && (proseCueCount >= 2 || lowercaseStartCount >= 2) {
                    continue
                }
            }

            let groupID = "s\(screenIndex)_vmenu_\(nextGroup)"
            nextGroup += 1
            for idx in chain {
                visitedVertical.insert(idx)
                membership[idx] = groupID
            }
        }

        // 2. Horizontal menu bars: 2+ short options sitting on the exact same visual row with clear column separation.
        //    Never kidnap lines that belong to a 2-line compound/staggered top title ("Mode" / "Select")
        //    into a horizontal menu bar with an unrelated choice across the screen ("1P MODE").
        var titlePairIndices = Set<Int>()
        for a in 0..<lines.count {
            for b in (a + 1)..<lines.count {
                if isCompoundTopTitlePair(lines[a], lines[b]) || isStaggeredTitlePair(lines[a], lines[b]) {
                    titlePairIndices.insert(a)
                    titlePairIndices.insert(b)
                }
            }
        }
        for i in 0..<lines.count where membership[i] == nil && !titlePairIndices.contains(i) && isMenuCandidate(lines[i]) {
            let bi = lines[i].screenNormalizedBox
            var rowGroup: [Int] = [i]
            for j in (i + 1)..<lines.count where membership[j] == nil && !titlePairIndices.contains(j) && isMenuCandidate(lines[j]) {
                let bj = lines[j].screenNormalizedBox
                let minH = min(bi.height, bj.height)
                let overlapY = min(bi.maxY, bj.maxY) - max(bi.minY, bj.minY)
                let gapX = max(bj.minX - bi.maxX, bi.minX - bj.maxX)
                if minH > 0, overlapY >= minH * 0.55, gapX >= 0.06 {
                    rowGroup.append(j)
                }
            }
            if rowGroup.count >= 2 {
                let groupID = "s\(screenIndex)_hmenu_\(nextGroup)"
                nextGroup += 1
                for idx in rowGroup {
                    membership[idx] = groupID
                }
            }
        }

        return membership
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

    /// True only when two boxes share the exact same visual text row (strict co-linear centers,
    /// baseline containment, or descender/ascender alignment), preventing tight-pitched retro
    /// dialogue lines from stealing horizontally disjoint right-edge words from the next line down.
    public static func areBoxesOnSameVisualRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let minH = min(a.height, b.height)
        let maxH = max(a.height, b.height)
        guard minH > 0, (maxH / minH) <= 1.85 else { return false }
        let overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        let centerAligned = abs(a.midY - b.midY) <= minH * 0.36
            && overlapY >= minH * 0.55
        let baselineContained = overlapY >= minH * 0.68
            && abs(a.maxY - b.maxY) <= maxH * 0.22
            && abs(a.midY - b.midY) <= minH * 0.44
        let ascenderAligned = overlapY >= minH * 0.62
            && abs(a.midY - b.midY) <= maxH * 0.45
        return centerAligned || baselineContained || ascenderAligned
    }

    /// Detects a compact 2-line right-staggered title header (e.g. `"Sky Palace" / "  Movement"`,
    /// `"Progress" / "   Log"`, `"Message" / "  Speed"`, `"Fight" / " Monsters"`) distinct from
    /// left-aligned or screen-centered vertical menu lists.
    private static func isStaggeredTitlePair(
        _ top: RBRecognizedLine,
        _ bottom: RBRecognizedLine
    ) -> Bool {
        let topText = top.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bottomText = bottom.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topText.isEmpty, !bottomText.isEmpty else { return false }
        guard !startsWithLowercaseContinuation(bottomText) else { return false }
        guard topText.count <= 22, bottomText.count <= 20 else { return false }
        guard extractLeadingMarker(topText) == nil, extractLeadingMarker(bottomText) == nil else { return false }
        guard !endsWithSentenceTerminator(topText), !endsWithSentenceTerminator(bottomText) else { return false }
        guard !isTabularStatLine(topText), !isTabularStatLine(bottomText) else { return false }
        guard !isAllCapsLatin(topText), !isAllCapsLatin(bottomText) else { return false }
        let topWords = topText.split(whereSeparator: \.isWhitespace).count
        let bottomWords = bottomText.split(whereSeparator: \.isWhitespace).count
        guard topWords >= 1 && topWords <= 3, bottomWords >= 1 && bottomWords <= 2 else { return false }

        let tb = top.screenNormalizedBox
        let bb = bottom.screenNormalizedBox
        let minH = min(tb.height, bb.height)
        let maxH = max(tb.height, bb.height)
        guard minH > 0, (maxH / minH) <= 1.65 else { return false }
        let gapY = bb.minY - tb.maxY
        guard gapY >= -minH * 0.25, gapY <= maxH * 0.90 else { return false }
        guard bb.minX >= tb.minX + 0.035,
              bb.midX >= tb.midX + 0.025,
              bb.minX <= tb.maxX + 0.03
        else {
            return false
        }
        // Never treat screen-centered vertical menus as staggered headers.
        if abs(tb.midX - 0.5) <= 0.08 && abs(bb.midX - 0.5) <= 0.08 {
            return false
        }
        let unionBox = tb.union(bb)
        return unionBox.width <= 0.44
    }

    private static let compoundTitleSecondWords: Set<String> = [
        "select", "menu", "screen", "options", "settings", "setup", "config",
        "test", "status", "log", "speed", "movement", "monsters", "mode",
    ]

    /// Detects a tall 2-line compound title banner in the upper screen (e.g. `"Mode" / "Select"`,
    /// `"Stage" / "Select"`, `"Character" / "Select"`, `"Sound" / "Test"`) while keeping parallel
    /// choice pairs (`"1P Mode" / "VS Mode"`, `"Yes" / "No"`, `"Beginner" / "Normal" / "Expert"`) separate.
    private static func isCompoundTopTitlePair(
        _ top: RBRecognizedLine,
        _ bottom: RBRecognizedLine
    ) -> Bool {
        let topText = top.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let bottomText = bottom.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topText.isEmpty, !bottomText.isEmpty else { return false }
        guard extractLeadingMarker(topText) == nil, extractLeadingMarker(bottomText) == nil else { return false }
        guard !endsWithSentenceTerminator(topText), !endsWithSentenceTerminator(bottomText) else { return false }
        guard !isTabularStatLine(topText), !isTabularStatLine(bottomText) else { return false }
        let topWords = topText.split(whereSeparator: \.isWhitespace)
        let bottomWords = bottomText.split(whereSeparator: \.isWhitespace)
        guard topWords.count >= 1 && topWords.count <= 2, bottomWords.count == 1 else { return false }

        let bottomLower = bottomText.lowercased()
        guard compoundTitleSecondWords.contains(bottomLower) else { return false }
        // Exclude parallel choices that share the same head word (e.g. "1P Mode" / "VS Mode").
        if topText.lowercased().contains(bottomLower) { return false }

        let tb = top.screenNormalizedBox
        let bb = bottom.screenNormalizedBox
        guard tb.minY <= 0.25 else { return false }
        let minH = min(tb.height, bb.height)
        let maxH = max(tb.height, bb.height)
        guard minH > 0, maxH >= 0.048, (maxH / minH) <= 1.75 else { return false }
        let gapY = bb.minY - tb.maxY
        guard gapY >= -minH * 0.35, gapY <= maxH * 0.70 else { return false }
        let alignedX = abs(tb.minX - bb.minX) <= 0.065 || abs(tb.midX - bb.midX) <= 0.075
        guard alignedX else { return false }
        return tb.union(bb).width <= 0.42
    }

    private static let rosterDisqualifyingUIWords: Set<String> = [
        "back", "option", "options", "data", "mode", "select", "start", "continue", "new",
        "save", "load", "exit", "quit", "yes", "no", "ok", "cancel", "level", "easy", "normal",
        "hard", "expert", "beginner", "stock", "time", "score", "high", "total", "attack",
        "magic", "item", "items", "equip", "skills", "status", "party", "map", "shop", "buy",
        "sell", "run", "defend", "guard", "fight", "move", "log", "speed", "play", "help",
        "sound", "music", "on", "off", "return", "stage", "world", "player", "game", "versus", "vs",
    ]

    /// Structurally detects 2D character portrait / roster grids (e.g. 2+ rows × 3+ columns of short
    /// name labels separated by tall portrait-tile vertical pitch `>= 2.5× textH`, containing no UI
    /// command verbs) so fighter/character portraits stay completely clean without any global blacklist.
    private static func detectPortraitRosterGridIndices(in lines: [RBRecognizedLine]) -> Set<Int> {
        guard lines.count >= 4 else { return [] }

        func isPortraitCellCandidate(_ line: RBRecognizedLine) -> Bool {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 14 else { return false }
            if endsWithSentenceTerminator(trimmed) || trimmed.contains(":") || trimmed.contains("/") {
                return false
            }
            if extractLeadingMarker(trimmed) != nil { return false }
            let box = line.screenNormalizedBox
            guard box.width <= 0.20, box.height <= 0.065 else { return false }
            let words = trimmed.split(whereSeparator: \.isWhitespace)
            guard words.count >= 1 && words.count <= 2 else { return false }
            // Portrait labels (Mario, DK, Link, Yoshi, Kirby, Fox, Pikachu, Ryu, Cloud) always start
            // with an uppercase letter (or CJK); pure lowercase prose words ("you", "am", "the",
            // "sent", "to", "recover", "your") are NEVER character portraits.
            if let firstLatin = trimmed.first(where: { $0.isLetter && $0.isASCII }), !firstLatin.isUppercase {
                return false
            }
            for w in words {
                let lower = String(w).trimmingCharacters(in: .punctuationCharacters).lowercased()
                if rosterDisqualifyingUIWords.contains(lower) {
                    return false
                }
            }
            return true
        }

        let candidates = lines.indices.filter { isPortraitCellCandidate(lines[$0]) }
        guard candidates.count >= 4 else { return [] }

        // Group candidate cells into horizontal rows sharing the same visual baseline.
        var rows: [[Int]] = []
        for idx in candidates {
            let box = lines[idx].screenNormalizedBox
            if let rIdx = rows.firstIndex(where: { row in
                guard let first = row.first else { return false }
                let fb = lines[first].screenNormalizedBox
                return abs(fb.midY - box.midY) <= max(fb.height, box.height) * 0.65
            }) {
                rows[rIdx].append(idx)
            } else {
                rows.append([idx])
            }
        }

        // Keep rows with >= 3 distinct horizontally separated cells.
        let wideRows: [(avgY: CGFloat, avgH: CGFloat, indices: [Int])] = rows.compactMap { row in
            let sorted = row.sorted { lines[$0].screenNormalizedBox.minX < lines[$1].screenNormalizedBox.minX }
            guard sorted.count >= 3 else { return nil }
            let avgY = sorted.map { lines[$0].screenNormalizedBox.midY }.reduce(0, +) / CGFloat(sorted.count)
            let avgH = sorted.map { lines[$0].screenNormalizedBox.height }.reduce(0, +) / CGFloat(sorted.count)
            return (avgY, avgH, sorted)
        }.sorted { $0.avgY < $1.avgY }

        guard !wideRows.isEmpty else { return [] }

        var suppressed = Set<Int>()
        // Case A: 2D portrait grid (>= 2 adjacent rows with >= 3 cells each, separated by tall portrait
        //         pitch >= 2.5× textH with no intervening prose text between rows, and column X-alignment).
        if wideRows.count >= 2 {
            for i in 0..<(wideRows.count - 1) {
                let top = wideRows[i]
                let bottom = wideRows[i + 1]
                let pitch = bottom.avgY - top.avgY
                let avgH = max(0.01, (top.avgH + bottom.avgH) * 0.5)
                guard pitch >= avgH * 2.5, pitch <= 0.36 else { continue }
                let rowSet = Set(top.indices).union(bottom.indices)
                let topMinX = top.indices.map { lines[$0].screenNormalizedBox.minX }.min() ?? 0
                let topMaxX = top.indices.map { lines[$0].screenNormalizedBox.maxX }.max() ?? 1
                let hasInterveningText = lines.indices.contains { idx in
                    guard !rowSet.contains(idx) else { return false }
                    let b = lines[idx].screenNormalizedBox
                    let betweenY = b.midY > top.avgY + avgH * 0.65 && b.midY < bottom.avgY - avgH * 0.65
                    let overlapsX = min(b.maxX, topMaxX) - max(b.minX, topMinX) > 0.04
                    return betweenY && overlapsX
                }
                guard !hasInterveningText else { continue }
                // Verify at least 2 columns align vertically across the two portrait rows.
                var alignedCols = 0
                for ti in top.indices {
                    let tMidX = lines[ti].screenNormalizedBox.midX
                    if bottom.indices.contains(where: { abs(lines[$0].screenNormalizedBox.midX - tMidX) <= 0.08 }) {
                        alignedCols += 1
                    }
                }
                if alignedCols >= 2 {
                    suppressed.formUnion(top.indices)
                    suppressed.formUnion(bottom.indices)
                }
            }
        }

        // Case B: Single horizontal strip of >= 4 evenly spaced ALL-CAPS short name cells in the upper/mid
        //         screen (when one row of a 2D roster wasn't read or a fighting game uses a 1×N portrait bar).
        for row in wideRows where row.indices.count >= 4 {
            let allCapsCount = row.indices.filter { idx in
                let t = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.allSatisfy { !$0.isLetter || $0.isUppercase }
            }.count
            if allCapsCount >= 3 && row.avgY <= 0.65 {
                suppressed.formUnion(row.indices)
            }
        }

        // Case C: Secondary portrait row partially occluded by a hand cursor (e.g. only 1-2 cells like "FOX"
        //         remaining readable directly beneath a confirmed >=3 ALL-CAPS portrait Row 1 in upper screen).
        let rowMeta: [(avgY: CGFloat, avgH: CGFloat, indices: [Int])] = rows.compactMap { row in
            guard !row.isEmpty else { return nil }
            let sorted = row.sorted { lines[$0].screenNormalizedBox.minX < lines[$1].screenNormalizedBox.minX }
            let avgY = sorted.map { lines[$0].screenNormalizedBox.midY }.reduce(0, +) / CGFloat(sorted.count)
            let avgH = sorted.map { lines[$0].screenNormalizedBox.height }.reduce(0, +) / CGFloat(sorted.count)
            return (avgY, avgH, sorted)
        }
        let anchorRows = wideRows.filter { row in
            let allCapsCount = row.indices.filter { idx in
                let t = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.allSatisfy { !$0.isLetter || $0.isUppercase }
            }.count
            return row.avgY <= 0.48 && (suppressed.contains(row.indices[0]) || allCapsCount >= 3)
        }
        for anchor in anchorRows {
            let anchorMinX = anchor.indices.map { lines[$0].screenNormalizedBox.minX }.min() ?? 0
            let anchorMaxX = anchor.indices.map { lines[$0].screenNormalizedBox.maxX }.max() ?? 1
            for secondary in rowMeta {
                let pitch = secondary.avgY - anchor.avgY
                let avgH = max(0.01, (anchor.avgH + secondary.avgH) * 0.5)
                guard pitch >= avgH * 1.8, pitch <= 0.36, secondary.avgY <= 0.62 else { continue }
                let withinAnchorX = secondary.indices.allSatisfy { idx in
                    let b = lines[idx].screenNormalizedBox
                    return b.minX >= anchorMinX - 0.06 && b.maxX <= anchorMaxX + 0.06
                }
                guard withinAnchorX else { continue }
                let rowSet = Set(anchor.indices).union(secondary.indices)
                let hasInterveningText = lines.indices.contains { idx in
                    guard !rowSet.contains(idx) else { return false }
                    let b = lines[idx].screenNormalizedBox
                    let betweenY = b.midY > anchor.avgY + avgH * 0.65 && b.midY < secondary.avgY - avgH * 0.65
                    let overlapsX = min(b.maxX, anchorMaxX) - max(b.minX, anchorMinX) > 0.04
                    return betweenY && overlapsX
                }
                guard !hasInterveningText else { continue }
                let secAllCaps = secondary.indices.contains { idx in
                    let t = lines[idx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return t.allSatisfy { !$0.isLetter || $0.isUppercase }
                }
                guard secAllCaps else { continue }
                suppressed.formUnion(anchor.indices)
                suppressed.formUnion(secondary.indices)
            }
        }

        return suppressed
    }

    private static func stripLeadingNavArrowArtifact(_ raw: String, screenBox: CGRect) -> String {
        guard screenBox.maxY <= 0.22 else { return raw }
        let navWords: Set<String> = ["back", "return", "exit", "cancel", "close"]
        return stripNavArrowPrefix(raw, allowedNavWords: navWords) ?? raw
    }

    private static let knownSelectorValueWords: Set<String> = [
        "easy", "normal", "hard", "very easy", "very hard", "beginner", "expert",
        "on", "off", "yes", "no", "auto", "manual", "fast", "slow", "stereo", "mono",
    ]

    private static func stripCursorAndSelectorArtifacts(
        _ raw: String,
        allowIsolatedDashStrip: Bool,
        allowIsolatedDotBulletStrip: Bool = false
    ) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return raw }

        // Strip spurious ASCII `- `, `*`, or isolated `•`/`·` cursor artifacts on colon-terminated keys
        // or isolated 1-2 word speaker/menu tabs (`- New Game`, `• Father`), while preserving multi-item lists.
        if text.hasPrefix("*") && !text.hasPrefix("**") {
            let afterStar = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            let isColonKey = afterStar.hasSuffix(":") || afterStar.hasSuffix("：")
            if isColonKey {
                text = afterStar
            }
        }
        if allowIsolatedDotBulletStrip,
           let firstScalar = text.unicodeScalars.first,
           (firstScalar == "•" || firstScalar == "·")
        {
            let afterDot = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            let words = afterDot.split(whereSeparator: \.isWhitespace)
            if words.count >= 1 && words.count <= 2 && !endsWithSentenceTerminator(afterDot) && !afterDot.isEmpty {
                text = afterDot
            }
        }
        if text.hasPrefix("- ") {
            let afterDash = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let isColonKey = afterDash.hasSuffix(":") || afterDash.hasSuffix("：")
            let words = afterDash.split(whereSeparator: \.isWhitespace)
            let isIsolatedMenuCursor = allowIsolatedDashStrip
                && words.count >= 1
                && words.count <= 3
                && !endsWithSentenceTerminator(afterDash)
            if isColonKey || isIsolatedMenuCursor {
                text = afterDash
            }
        }
        if (text.hasSuffix(" •") || text.hasSuffix(" ·")), text.count <= 36 {
            let stripped = String(text.dropLast(2)).trimmingCharacters(in: .whitespaces)
            if stripped.count >= 3 {
                text = stripped
            }
        }

        // Strip flanking selector chevrons / OCR-mangled triangles (`◀ EASY ▶`, `4 EASY >`, `a -EASY`, `-EASY`, `< ON >` -> `EASY`, `ON`)
        // without ever removing genuine vertical list cursors (`▶ Normal`, `> Attack`) or English prose ("a normal").
        if extractLeadingMarker(text) == nil {
            let singleClean = text.trimmingCharacters(in: CharacterSet(charactersIn: "-◀▶◄►<>«»|[] "))
            if !singleClean.isEmpty && singleClean != text && knownSelectorValueWords.contains(singleClean.lowercased()) {
                return singleClean
            }
        }
        let coreTokens = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if coreTokens.count >= 2 && coreTokens.count <= 4 {
            let leftOnlySelectorTokens: Set<String> = ["◀", "◄", "<", "«", "4", "|", "[", "-"]
            let rightEdgeNoise: Set<String> = ["◀", "▶", "◄", "►", "<", ">", "«", "»", "|", "]"]
            var start = 0
            var end = coreTokens.count
            while end > start && (rightEdgeNoise.contains(coreTokens[end - 1]) || coreTokens[end - 1].allSatisfy({ "◀▶◄►<>«»|[]".contains($0) })) {
                end -= 1
            }
            let hasRightEdgeNoise = end < coreTokens.count
            while start < end {
                let tok = coreTokens[start]
                let restAfter = coreTokens[(start + 1)..<end].joined(separator: " ")
                let restTrimmedUpper = restAfter
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-◀▶◄►<>«»|[] "))
                let restIsUppercaseSelector = !restTrimmedUpper.isEmpty
                    && !restTrimmedUpper.contains(where: \.isLowercase)
                    && knownSelectorValueWords.contains(restTrimmedUpper.lowercased())
                let isArrowTextSpeck = (tok.lowercased() == "a-" || (tok.lowercased() == "a" && (hasRightEdgeNoise || restIsUppercaseSelector)))
                let allowLeft = isArrowTextSpeck || (hasRightEdgeNoise
                    ? (leftOnlySelectorTokens.contains(tok) || rightEdgeNoise.contains(tok) || tok.allSatisfy({ "◀▶◄►<>«»|[]".contains($0) }))
                    : leftOnlySelectorTokens.contains(tok))
                if allowLeft {
                    start += 1
                } else {
                    break
                }
            }
            if start < end && (hasRightEdgeNoise || start > 0) && (start > 0 || end < coreTokens.count) {
                let candidate = coreTokens[start..<end]
                    .joined(separator: " ")
                    .trimmingCharacters(in: CharacterSet(charactersIn: "-◀▶◄►<>«»|[] "))
                if knownSelectorValueWords.contains(candidate.lowercased()) {
                    text = candidate
                }
            }
        }
        return text
    }

    private static let hardwareBootBrandAnchors: Set<String> = [
        "sony", "nintendo", "sega", "playstation", "squaresoft", "capcom", "konami",
        "namco", "atari", "snk", "scee", "scea", "scei", "hudson", "enix", "quintet",
        "bandai", "taito", "tecmo", "hal", "rare", "rareware",
    ]

    private static let hardwareBootIdentityTokens: Set<String> = [
        "computer", "entertainment", "enterprises", "enterprise", "corporation", "corp",
        "europe", "america", "japan", "inc", "ltd", "co", "interactive", "systems",
        "system", "licensed", "by", "presents", "present", "tm", "sm", "laboratory",
    ]

    private static func detectHardwareBootLogoIndices(in lines: [RBRecognizedLine]) -> Set<Int> {
        guard !lines.isEmpty else { return [] }
        // Never suppress on screens containing genuine narrative dialogue or multi-word prose sentences.
        let hasProseDialogue = lines.contains { line in
            let t = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let words = t.split(whereSeparator: \.isWhitespace).count
            let hasLower = t.contains(where: { $0.isASCII && $0.isLetter && $0.isLowercase })
            return hasLower && words >= 5
        }
        guard !hasProseDialogue else { return [] }

        var hasBrandAnchor = false
        var logoCandidateIndices = Set<Int>()
        for (idx, line) in lines.enumerated() {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTokens = trimmed.split(whereSeparator: \.isWhitespace)
            guard !rawTokens.isEmpty, rawTokens.count <= 6 else { continue }
            let cleanTokens = rawTokens.map {
                String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".,©®™()[]/:;-")).lowercased()
            }.filter { !$0.isEmpty }
            guard !cleanTokens.isEmpty else { continue }

            var allBrandOrIdentity = true
            for tok in cleanTokens {
                if hardwareBootBrandAnchors.contains(tok) {
                    hasBrandAnchor = true
                } else if !hardwareBootIdentityTokens.contains(tok) {
                    allBrandOrIdentity = false
                    break
                }
            }
            if allBrandOrIdentity {
                logoCandidateIndices.insert(idx)
            }
        }
        guard hasBrandAnchor else { return [] }
        return logoCandidateIndices
    }

    /// Post-processes translated text to fix typographic artifacts (`".?"` -> `"...?"`, `":..."` -> `" : ..."`,
    /// spurious trailing `":"` instead of `","` on incomplete clauses) while leaving unrelated text intact.
    public static func polishTranslatedTypography(
        source: String,
        translated: String,
        targetLanguage: String
    ) -> String {
        let src = source.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return out }

        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard targetNorm == "fr" else { return out }

        if out.contains("S'il-vous-plaît") {
            out = out.replacingOccurrences(of: "S'il-vous-plaît", with: "S'il vous plaît")
        }
        if out.contains("s'il-vous-plaît") {
            out = out.replacingOccurrences(of: "s'il-vous-plaît", with: "s'il vous plaît")
        }
        if out.contains("S'il-vous-plait") {
            out = out.replacingOccurrences(of: "S'il-vous-plait", with: "S'il vous plaît")
        }
        if out.contains("s'il-vous-plait") {
            out = out.replacingOccurrences(of: "s'il-vous-plait", with: "s'il vous plaît")
        }

        let srcEndsEllipsisQuestion = src.hasSuffix("...?") || src.hasSuffix("…?")
        let srcEndsEllipsis = src.hasSuffix("...") || src.hasSuffix("…")

        if out.contains(":...") {
            out = out.replacingOccurrences(of: ":...", with: " : ...")
        }
        if out.contains(": . . .") {
            out = out.replacingOccurrences(of: ": . . .", with: ": ... ")
        } else if out.contains(": . .") {
            out = out.replacingOccurrences(of: ": . .", with: ": ... ")
        } else if !out.contains(": ..."), out.contains(": ..") {
            out = out.replacingOccurrences(of: ": ..", with: ": ... ")
        }
        if out.hasSuffix(".?") {
            out = String(out.dropLast(2)) + (srcEndsEllipsisQuestion ? "...?" : "?")
        } else if out.hasSuffix(".!") {
            out = String(out.dropLast(2)) + (srcEndsEllipsis ? "...!" : "!")
        }

        // Apple MT sometimes maps trailing comma on an open RPG dialogue page ("...about the Crystals,")
        // to a trailing colon ("...sur les cristaux :"). Restore the comma cleanly.
        let srcWords = src.split(whereSeparator: \.isWhitespace).count
        if (src.hasSuffix(",") || srcWords >= 4) && !src.hasSuffix(":") && !src.hasSuffix("：") {
            if out.hasSuffix(" :") {
                out = String(out.dropLast(2)) + ","
            } else if out.hasSuffix(":") {
                out = String(out.dropLast()) + ","
            }
        }

        // Consistent French RPG speaker role prefix when Apple MT leaves a generic English role tag
        // untranslated (`King : Et vous ?` -> `Roi : Et vous ?`, matching `Roi : Silence !` in the same box).
        let frenchRoleSpeakerTags: [String: String] = [
            "king": "Roi",
            "queen": "Reine",
            "crew": "Équipage",
            "captain": "Capitaine",
            "soldier": "Soldat",
            "guard": "Garde",
            "knight": "Chevalier",
            "elder": "Ancien",
            "merchant": "Marchand",
            "villager": "Villageois",
            "narrator": "Narrateur",
            "innkeeper": "Aubergiste",
            "shopkeeper": "Boutiquier",
            "priest": "Prêtre",
            "monk": "Moine",
            "wizard": "Sorcier",
            "voice": "Voix",
            "stranger": "Inconnu",
        ]
        if let srcColon = src.firstIndex(of: ":") ?? src.firstIndex(of: "：") {
            let srcPrefix = src[..<srcColon].trimmingCharacters(in: .whitespaces)
            if let frRole = frenchRoleSpeakerTags[srcPrefix.lowercased()],
               let outColon = out.firstIndex(of: ":") ?? out.firstIndex(of: "：")
            {
                let outPrefix = out[..<outColon].trimmingCharacters(in: .whitespaces)
                if outPrefix.lowercased() == srcPrefix.lowercased() {
                    let afterColon = out[out.index(after: outColon)...].trimmingCharacters(in: .whitespaces)
                    out = afterColon.isEmpty ? "\(frRole) :" : "\(frRole) : \(afterColon)"
                }
            }
        }

        // Natural French gaming idioms when Apple MT translates combat/military cues literally:
        // 1. `"More incoming!"` -> `"D'autres en approche !"` (instead of nonsensical `"Plus d'entrée !"`).
        if let moreIncRx = try? NSRegularExpression(pattern: #"(?i)\bmore\s+incoming(?=\s*[!.…]|$)"#),
           moreIncRx.firstMatch(in: src, range: NSRange(src.startIndex..<src.endIndex, in: src)) != nil,
           let badMoreRx = try? NSRegularExpression(
               pattern: #"(?i)\b(plus\s+d['’]entrée|plus\s+à\s+venir|plus\s+entrante?s?|encore\s+d['’]entrée|plus\s+d['’]arrivées)\b"#
           )
        {
            let nsOut = out as NSString
            let matches = badMoreRx.matches(in: out, range: NSRange(location: 0, length: nsOut.length))
            for match in matches.reversed() {
                let matched = nsOut.substring(with: match.range)
                let rep = (matched.first?.isUppercase == true) ? "D'autres en approche" : "d'autres en approche"
                out = (out as NSString).replacingCharacters(in: match.range, with: rep)
            }
        }
        // 2. `"Monsters incoming!"` / `"Enemies incoming!"` / `"Incoming!"` -> `"Monstres en approche !"`
        //    / `"Ennemis en approche !"` / `"En approche !"` (instead of calendar `"à venir"` / `"d'entrée"`).
        if let subIncRx = try? NSRegularExpression(
            pattern: #"(?i)(?:^|[:.!?…]\s*|\b(?!more\b|the\b|a\b|an\b|my\b|your\b|our\b|their\b|his\b|her\b|its\b|this\b|that\b|of\b|from\b|with\b|for\b)[A-Za-z]+\s+)incoming(?=\s*[!.…]|$)"#
        ),
           subIncRx.firstMatch(in: src, range: NSRange(src.startIndex..<src.endIndex, in: src)) != nil,
           let badIncRx = try? NSRegularExpression(
               pattern: #"(?i)\b(à\s+venir|d['’]entrée|entrante?s?)\b(?=\s*[!.…]|$)"#
           )
        {
            let nsOut = out as NSString
            let matches = badIncRx.matches(in: out, range: NSRange(location: 0, length: nsOut.length))
            for match in matches.reversed() {
                let matched = nsOut.substring(with: match.range)
                let rep = (matched.first?.isUppercase == true) ? "En approche" : "en approche"
                out = (out as NSString).replacingCharacters(in: match.range, with: rep)
            }
        }
        // 3. Military/royal `"Dismissed, Cecil."` / `"Dismissed!"` -> `"Vous pouvez disposer, Cecil."` / `"Rompez !"`
        //    (instead of broken Apple MT `"Mis au revoir, Cecil."`).
        if let dismissedRx = try? NSRegularExpression(
            pattern: #"(?i)(?:^|[.!?…:]\s*)dismissed(?:(\s*,)|(?=\s*[!.…]|$))"#
        ),
           let srcDismissMatch = dismissedRx.firstMatch(in: src, range: NSRange(src.startIndex..<src.endIndex, in: src)),
           let badDismissRx = try? NSRegularExpression(
               pattern: #"(?i)\b(mis\s+au\s+revoir|rejetée?s?|licenciée?s?)\b(?=\s*[,!.…]|$)"#
           )
        {
            let hasAddresseeComma = srcDismissMatch.numberOfRanges >= 2 && srcDismissMatch.range(at: 1).location != NSNotFound
            let nsOut = out as NSString
            let matches = badDismissRx.matches(in: out, range: NSRange(location: 0, length: nsOut.length))
            for match in matches.reversed() {
                let matched = nsOut.substring(with: match.range)
                let upper = matched.first?.isUppercase == true
                let rep: String
                if hasAddresseeComma {
                    rep = upper ? "Vous pouvez disposer" : "vous pouvez disposer"
                } else {
                    rep = upper ? "Rompez" : "rompez"
                }
                out = (out as NSString).replacingCharacters(in: match.range, with: rep)
            }
        }

        while out.contains("  ") {
            out = out.replacingOccurrences(of: "  ", with: " ")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strict transitive reading-order sort: sorts deterministically by vertical center, groups ONLY
    /// horizontally disjoint fragments sharing the same visual baseline/row (never chaining across
    /// stacked dialogue lines!), and sorts each row left-to-right so tightly spaced retro dialogue lines
    /// can NEVER invert word order.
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

        var rows: [(anchorBox: CGRect, items: [RBRecognizedLine])] = []
        rows.reserveCapacity(byY.count)
        for idx in byY.indices {
            let line = byY[idx]
            let lb = line.screenNormalizedBox
            if let lastIdx = rows.indices.last {
                let anchor = rows[lastIdx].anchorBox
                let sameRowY = areBoxesOnSameVisualRow(anchor, lb)
                // Critical anti-scrambling invariant: two fragments that overlap horizontally sit on
                // DIFFERENT stacked lines and MUST NEVER be placed into the same horizontal row!
                let overlapsHorizontally = rows[lastIdx].items.contains { existing in
                    let eb = existing.screenNormalizedBox
                    let ox = min(eb.maxX, lb.maxX) - max(eb.minX, lb.minX)
                    let minW = min(eb.width, lb.width)
                    return minW > 0 && ox > minW * 0.20
                }
                // Lookahead guard: when `line` sits vertically between `rows[lastIdx]` (e.g. a short trailing
                // line `"entry."`) and an upcoming line below that overlaps `rows[lastIdx]` horizontally
                // (e.g. `"Press"`), keep `line` (`"START Button"`) with the row below if closer in Y!
                var belongsToUpcomingRowBelow = false
                if sameRowY && !overlapsHorizontally && (idx + 1) < byY.count {
                    let lookaheadLimitY = anchor.midY + max(anchor.height, lb.height) * 2.10
                    for nextIdx in (idx + 1)..<byY.count {
                        let nb = byY[nextIdx].screenNormalizedBox
                        if nb.midY > lookaheadLimitY { break }
                        let overlapsCurrentRow = rows[lastIdx].items.contains { existing in
                            let eb = existing.screenNormalizedBox
                            let ox = min(eb.maxX, nb.maxX) - max(eb.minX, nb.minX)
                            let minW = min(eb.width, nb.width)
                            return minW > 0 && ox > minW * 0.20
                        }
                        if overlapsCurrentRow
                            && abs(lb.midY - nb.midY) + 0.002 < abs(lb.midY - anchor.midY)
                        {
                            belongsToUpcomingRowBelow = true
                            break
                        }
                    }
                }
                if sameRowY && !overlapsHorizontally && !belongsToUpcomingRowBelow {
                    rows[lastIdx].items.append(line)
                    continue
                }
            }
            rows.append((anchorBox: lb, items: [line]))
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

    private static func resolveOverlappingClusters(
        _ input: [(lines: [RBRecognizedLine], menuGroupID: String?)]
    ) -> [(lines: [RBRecognizedLine], menuGroupID: String?)] {
        var clusters = input
        var didMerge = true
        while didMerge && clusters.count > 1 {
            didMerge = false
            outer: for i in 0..<(clusters.count - 1) {
                let boxI = clusterBoundingBox(clusters[i].lines)
                for j in (i + 1)..<clusters.count {
                    // Never forcibly re-merge discrete menu options whose bounding boxes merely brush at edges.
                    if clusters[i].menuGroupID != nil || clusters[j].menuGroupID != nil {
                        continue
                    }
                    let boxJ = clusterBoundingBox(clusters[j].lines)
                    let minH = min(boxI.height, boxJ.height)
                    let verticalOverlap = min(boxI.maxY, boxJ.maxY) - max(boxI.minY, boxJ.minY)
                    // Distinct vertically stacked single-line rows that only touch slightly at padding edges
                    // (e.g. stacked menu items or title lines) must stay separate.
                    if minH > 0,
                       abs(boxI.midY - boxJ.midY) >= minH * 0.55,
                       verticalOverlap < minH * 0.55
                    {
                        continue
                    }
                    if RBTranslationStabilizer.overlapRatio(boxI, boxJ) >= 0.25 {
                        clusters[i].lines = sortLinesInReadingOrder(clusters[i].lines + clusters[j].lines)
                        clusters.remove(at: j)
                        didMerge = true
                        break outer
                    }
                }
            }
        }
        return clusters
    }

    private static let preservedSingleWordUIAllowlist: Set<String> = rosterDisqualifyingUIWords.union([
        "menu", "close", "next", "prev", "pause", "settings", "skip", "retry", "resume",
        "continue", "cancel", "confirm", "accept", "decline", "memo", "characters", "character",
        "language", "back", "yes", "no", "ok", "start", "normal", "easy", "hard", "expert", "beginner",
    ])

    private static func shouldSuppressNoisyBlock(
        text: String,
        lineCount: Int,
        averageConfidence: Float,
        screenBox: CGRect,
        isMenuOption: Bool,
        activeMultiLineDialogueBoxes: [CGRect] = []
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasCJK = trimmed.unicodeScalars.contains(where: isCJKScalar)
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        let hasActiveMultiLineDialogue = !activeMultiLineDialogueBoxes.isEmpty
        let isSpeakerTabDirectlyAboveDialogue = activeMultiLineDialogueBoxes.contains { db in
            let gapY = db.minY - screenBox.maxY
            let overlapsX = screenBox.minX >= db.minX - 0.04 && screenBox.maxX <= db.maxX + 0.04
            return gapY >= -0.02 && gapY <= 0.085 && overlapsX && averageConfidence >= 0.72
        }

        // 1. Suppress isolated tiny low-confidence sprite/cloud hallucinations (e.g. "Demi-cadrati",
        //    or tiny isolated single-word "Half" / "Demi" floating over an open-sky character sprite)
        //    without touching detected menu options or valid speaker tabs right above a dialogue box.
        if !isMenuOption && lineCount == 1 && !hasCJK && words.count <= 2 && trimmed.count <= 14 {
            if averageConfidence < 0.48 {
                return true
            }
            let hasSuspiciousSpritePunct = trimmed.contains("-") || trimmed.contains(":") || trimmed.contains(";")
            if hasSuspiciousSpritePunct && screenBox.width <= 0.12 && screenBox.height <= 0.045 && averageConfidence < 0.65 {
                return true
            }
            if !isSpeakerTabDirectlyAboveDialogue
                && words.count == 1
                && trimmed.count <= 8
                && !endsWithSentenceTerminator(trimmed)
            {
                let cleanLower = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}")).lowercased()
                if !preservedSingleWordUIAllowlist.contains(cleanLower) {
                    let compactMidScreen = screenBox.width <= 0.12
                        && screenBox.height <= 0.060
                        && screenBox.minY >= 0.18
                        && screenBox.maxY <= 0.85
                        && averageConfidence < 0.88
                    let spriteGhostDuringDialogue = hasActiveMultiLineDialogue
                        && screenBox.width <= 0.14
                        && screenBox.height <= 0.070
                        && screenBox.minY >= 0.18
                        && screenBox.maxY <= 0.68
                        && averageConfidence < 0.96
                    if compactMidScreen || spriteGhostDuringDialogue {
                        return true
                    }
                }
            }
        }

        // 2. Suppress fragmentary copyright stubs and licensing notices on title/BIOS screens.
        if !isMenuOption && lineCount <= 3 && isFragmentaryCopyrightStub(trimmed, screenBox: screenBox) {
            return true
        }

        // 3. Suppress in-game gameplay HUD bars (evaluated in console screen coordinates).
        if isGameplayHUD(
            trimmed,
            overlayBox: screenBox,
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
        guard !trimmed.isEmpty else { return false }
        var upperASCII = 0
        var lowerASCII = 0
        for ch in trimmed where ch.isLetter && ch.isASCII {
            if ch.isUppercase { upperASCII += 1 } else { lowerASCII += 1 }
        }
        // A majority-uppercase UI command prefixed by a tiny dim watermark fragment ("se VS MODE")
        // is NOT a lowercase prose continuation.
        if upperASCII > lowerASCII && upperASCII >= 2 {
            return false
        }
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
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        if let lastWord = words.last {
            let clean = String(lastWord).trimmingCharacters(in: .punctuationCharacters)
            // Keep 2-word Title-Case menu toggles like "Sound On" / "Log In" distinct from prose continuations,
            // while recognizing sentence-mid capitalized words inside full prose lines ("was imperative. His").
            let startsCapitalized = clean.first?.isUppercase ?? false
            let hasInternalSentencePunct = trimmed.contains(". ") || trimmed.contains("! ") || trimmed.contains("? ")
            let allowCapitalizedProseCue = words.count >= 3 || hasInternalSentencePunct
            if (!startsCapitalized || allowCapitalizedProseCue) && latinContinuationEndWords.contains(clean.lowercased()) {
                return true
            }
        }
        return false
    }

    private static func startsWithDialogueSpeakerPrefix(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let colonIdx = trimmed.firstIndex(of: ":") ?? trimmed.firstIndex(of: "：")
        guard let colonIdx else { return false }
        let prefix = trimmed[..<colonIdx].trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty,
              prefix.count <= 14,
              prefix.filter(\.isLetter).count >= 2,
              !prefix.contains(where: { ".!?。！？/\\".contains($0) })
        else {
            return false
        }
        let afterColon = trimmed.index(after: colonIdx)
        if afterColon < trimmed.endIndex {
            let nextChar = trimmed[afterColon]
            if nextChar.isNumber || nextChar == "/" {
                return false
            }
        }
        return true
    }

    private static func endsWithSentenceTerminator(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return ".!?。！？…".contains(last)
    }

    private static func endsWithEllipsisOrAbbreviation(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") {
            return true
        }
        let lower = trimmed.lowercased()
        let abbrevs = ["mr.", "mrs.", "ms.", "dr.", "st.", "no.", "vs."]
        return abbrevs.contains { lower.hasSuffix($0) }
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
        if trimmed.contains(". ") || trimmed.contains("! ") || trimmed.contains("? ") {
            return false
        }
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
            //     "Story mode" / "Action mode", "New Game" / "Continue" / "Return to Main Menu", "Magic" / "Item"),
            //     while allowing a short speaker/addressee heading ("Sir CO") to stay inside its dialogue box
            //     when followed by a significantly wider multi-word prose line.
            let bothCentered = abs(pb.midX - nb.midX) <= 0.055
                && abs(pb.minX - nb.minX) >= 0.015
            if !prevAllCaps && !nextAllCaps && isShortStandaloneLabel(prevText) {
                if isStaggeredTitlePair(previousLine, nextLine) || isCompoundTopTitlePair(previousLine, nextLine) {
                    return false
                }
                // Keep multi-line button/control instructions (e.g. "Press B Button" above "To enter any letter")
                // together inside the same dialogue instruction block instead of detaching the lead line.
                let instructionLeadVerbs: Set<String> = [
                    "press", "hold", "push", "tap", "hit", "release", "use", "select", "choose", "enter", "move",
                ]
                let continuationConnectorsLower = [
                    "to ", "for ", "once ", "when ", "before ", "after ", "until ", "while ",
                    "so ", "that ", "and ", "or ", "if ", "with ", "from ",
                ]
                let prevFirstWord = prevText
                    .split(whereSeparator: \.isWhitespace)
                    .first
                    .map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() } ?? ""
                let nextLowerTrim = nextText.lowercased()
                let isLeftAlignedInstructionContinuation = !bothCentered
                    && abs(pb.minX - nb.minX) <= 0.045
                    && (instructionLeadVerbs.contains(prevFirstWord)
                        || continuationConnectorsLower.contains(where: { nextLowerTrim.hasPrefix($0) }))
                if isLeftAlignedInstructionContinuation {
                    return false
                }
                let prevWordsCount = prevText.split(whereSeparator: \.isWhitespace).count
                let nextWords = nextText.split(whereSeparator: \.isWhitespace).count
                let isOffsetSpeakerTabAboveDialogue = prevWordsCount <= 2
                    && pb.width <= 0.34
                    && !endsWithSentenceTerminator(prevText)
                    && (nb.width >= pb.width * 1.50 || nextWords >= 4)
                    && pb.minX >= nb.minX + 0.065
                    && abs(pb.minX - nb.minX) >= 0.075
                if isOffsetSpeakerTabAboveDialogue {
                    return true
                }
                let isDialogueSpeakerAboveProse = !bothCentered
                    && pb.width <= 0.36
                    && (nextWords >= 4 || nb.width >= pb.width * 1.35)
                    && abs(pb.minX - nb.minX) <= 0.055
                if !isDialogueSpeakerAboveProse {
                    if isShortStandaloneLabel(nextText) {
                        return true
                    }
                    if !endsWithSentenceTerminator(nextText),
                       nextWords <= 3,
                       nextText.count <= 34,
                       (bothCentered || verticalGap >= maxH * 0.28)
                    {
                        return true
                    }
                }
            }

            // 5b. ALL-CAPS stacked menu items or centered title/copyright lines:
            //     - centered lines with differing widths (e.g. "ALL RIGHTS RESERVED" / "COPYRIGHT ..."),
            //     - OR compact <=2-word menu entries ("NEW GAME" / "CONTINUE" / "OPTIONS", "YES" / "NO"),
            //     while preserving left-aligned multi-word ALL-CAPS wrapped dialogue ("THE DARK LORD" / "HAS RETURNED").
            if prevAllCaps && nextAllCaps {
                if isCompoundTopTitlePair(previousLine, nextLine) {
                    return false
                }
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
            let prevWithoutTrailingCommaWords = prevWithoutTrailingComma.split(whereSeparator: \.isWhitespace)
            let prevAllWordsStartUppercase = !prevWithoutTrailingCommaWords.isEmpty
                && prevWithoutTrailingCommaWords.allSatisfy { w in
                    w.first(where: \.isLetter)?.isUppercase ?? false
                }
            let separator: String?
            let prevHadSpeakerAndTerminator = startsWithDialogueSpeakerPrefix(prevTrim) && endsWithSentenceTerminator(prevTrim)
            let currStartsFuzzySpeaker: Bool = {
                guard prevHadSpeakerAndTerminator, !currLowerCont else { return false }
                let words = currTrim.split(whereSeparator: \.isWhitespace).map(String.init)
                guard words.count >= 2 else { return false }
                let firstWord = words[0]
                guard firstWord.count >= 3 && firstWord.count <= 14,
                      let sepChar = firstWord.last, ";.,".contains(sepChar)
                else {
                    return false
                }
                let stem = String(firstWord.dropLast())
                return isCleanTitleCaseProperNounCore(stem)
                    && (words[1].first(where: \.isLetter)?.isUppercase ?? false)
            }()
            if ordered.count >= 3,
               medianGap > 0.002,
               gap >= max(medianGap * 1.65, maxH * 0.55),
               !currLowerCont,
               !endsWithContinuationCue(prevTrim),
               (endsWithSentenceTerminator(prevTrim)
                   || startsWithDialogueSpeakerPrefix(currTrim)
                   || extractLeadingMarker(currTrim) != nil
                   || gap >= max(medianGap * 2.35, maxH * 1.35))
            {
                separator = "\n\n"
            } else if extractLeadingMarker(currTrim) != nil
                || startsWithDialogueSpeakerPrefix(currTrim)
                || currStartsFuzzySpeaker
            {
                separator = "\n"
            } else if (prevTrim.hasSuffix(":") || prevTrim.hasSuffix("：")),
                      !startsWithDialogueSpeakerPrefix(String(prevTrim.dropLast())),
                      prevTrim.split(whereSeparator: \.isWhitespace).count <= 3,
                      (prevTrim.count <= 24 || pb.width < blockMaxWidth * 0.65)
            {
                separator = "\n"
            } else if endsWithSentenceTerminator(prevTrim),
                      pb.width < blockMaxWidth * 0.80,
                      (!currLowerCont || !endsWithEllipsisOrAbbreviation(prevTrim))
            {
                separator = "\n"
            } else if !currLowerCont,
                      prevAllWordsStartUppercase,
                      !endsWithContinuationCue(prevWithoutTrailingComma),
                      !isAllCapsLatin(prevTrim),
                      prevTrim.count <= 16,
                      prevWithoutTrailingCommaWords.count <= 2,
                      pb.width < blockMaxWidth * 0.48
            {
                // Short speaker / addressee heading line inside a dialogue box (e.g. "Sir COO" / "Sir COO,"),
                // never misclassifying clause openers like "But first," as a separate heading.
                separator = "\n"
            } else if let firstCurr = currTrim.unicodeScalars.first,
                      (firstCurr == "「" || firstCurr == "『" || firstCurr == "—")
            {
                separator = "\n"
            } else if ordered.count == 2 && (isStaggeredTitlePair(prev, curr) || isCompoundTopTitlePair(prev, curr)) {
                // Keep 2-line staggered title headers ("Sky Palace Movement", "Progress Log",
                // "Message Speed", "Fight Monsters") and tall compound top titles ("Mode Select")
                // as one unified translation segment.
                separator = nil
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
            var segBox = first.screenNormalizedBox
            for line in para.lines.dropFirst() {
                combined = joinFragments(combined, line.text, sameLine: false)
                segBox = segBox.union(line.screenNormalizedBox)
            }
            if let extracted = extractLeadingMarker(combined) {
                segments.append(
                    RBStructuredTextSegment(
                        leadingMarker: extracted.marker,
                        text: extracted.body,
                        trailingSeparator: para.separatorAfter,
                        screenNormalizedBox: segBox
                    )
                )
            } else {
                segments.append(
                    RBStructuredTextSegment(
                        leadingMarker: "",
                        text: combined,
                        trailingSeparator: para.separatorAfter,
                        screenNormalizedBox: segBox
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

        // Never glue a bright foreground UI item onto a dim background watermark fragment.
        if abs(left.foregroundProminence - right.foregroundProminence) >= 0.45 {
            return false
        }

        // Strict co-linear same-row check prevents stealing right-edge tokens from the next stacked line.
        guard areBoxesOnSameVisualRow(lb, rb) else { return false }

        // Horizontal gap must represent normal word spacing, not two distant columns or stat values.
        let gapX = rb.minX - lb.maxX
        let leftTrim = left.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rightTrim = right.text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Never let watermark gibberish ("Super-", ", Oros") merge onto an adjacent clean label during Step 1.
        if isLikelyOCRGibberish(leftTrim) || isLikelyOCRGibberish(rightTrim) {
            return false
        }

        // Never glue a key:value settings label ("LEVEL :", "STOCK :", "LEVEL ·") onto its separate value column ("EASY", "3").
        if (leftTrim.hasSuffix(":") || leftTrim.hasSuffix("：") || leftTrim.hasSuffix("·")
            || rightTrim.hasPrefix(":") || rightTrim.hasPrefix("：") || rightTrim.hasPrefix("·"))
            && gapX > avgH * 0.55
        {
            return false
        }

        // Guard against sentence-ending fragments on one row stealing tokens from the next tightly stacked row.
        let leftWords = leftTrim.split(whereSeparator: \.isWhitespace)
        let rightFirst = rightTrim.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? rightTrim
        if endsWithSentenceTerminator(leftTrim),
           (gapX > avgH * 0.85 && rb.midY > lb.midY + minH * 0.16)
           || (rb.midY > lb.midY + minH * 0.08 && gapX > avgH * 0.30)
           || (leftWords.count <= 2 && isAllCapsLatin(rightFirst) && gapX > avgH * 0.30)
        {
            return false
        }

        // Never glue a tiny stray lowercase/watermark prefix ("se", "pre", "ce", "Liper", "Super")
        // onto a known ALL-CAPS command ("VS MODE", "1P MODE", "OPTION", "DATA").
        let rightUpperCompact = rightTrim.lowercased()
        let isKnownMenuCommandRight = ["vs mode", "1p mode", "option", "options", "data", "1p game", "back"].contains(rightUpperCompact)
        if leftWords.count == 1, isKnownMenuCommandRight {
            let isStrayLower = leftTrim.count <= 3 && leftTrim.allSatisfy { $0.isLetter && $0.isLowercase }
            let leftCleanLower = leftTrim.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}«»-")).lowercased()
            let allowedMixPrefixes: Set<String> = ["press", "hold", "push", "tap", "hit", "use", "start", "select", "play", "enter", "open", "choose", "mode", "bonus", "training"]
            let isMixedWatermark = leftTrim.count <= 10
                && leftTrim.contains(where: { $0.isASCII && $0.isLetter && $0.isLowercase })
                && !allowedMixPrefixes.contains(leftCleanLower)
                && (gapX > avgH * 0.35 || abs(left.foregroundProminence - right.foregroundProminence) >= 0.18)
            if isStrayLower || isMixedWatermark {
                return false
            }
        }

        // Never glue an ALL-CAPS standalone menu command ("OPTION", "DATA", "BACK", "VS MODE") onto a
        // Title-Case background logo fragment ("Smash", "Super") across a visible gap, while still allowing
        // normal lowercase prose continuations after an ALL-CAPS word ("START to begin", "COO is awake").
        let leftWordCount = leftTrim.split(whereSeparator: \.isWhitespace).count
        let leftAllCapsCommand = isAllCapsLatin(leftTrim) && leftWordCount <= 2
        let rightStartsUpper = rightTrim.first(where: \.isLetter)?.isUppercase ?? false
        let rightHasLower = rightTrim.contains(where: { $0.isLetter && $0.isLowercase })
        if leftAllCapsCommand && rightStartsUpper && rightHasLower && gapX > avgH * 0.40 {
            return false
        }

        // Do not glue a stray low-confidence single Latin letter (e.g. "!" misread as "Y" after "READY")
        // unless preceded by a button-prompt verb ("Press Y", "Hold B") or keyboard row.
        if rightTrim.count == 1,
           right.confidence < 0.72,
           let scalar = rightTrim.unicodeScalars.first,
           isASCIILatin(scalar)
        {
            let prevLastWord = leftTrim
                .split(whereSeparator: \.isWhitespace)
                .last
                .map { String($0).trimmingCharacters(in: .punctuationCharacters).lowercased() } ?? ""
            if !buttonPromptVerbs.contains(prevLastWord) && leftTrim.count > 1 {
                return false
            }
        }
        let isInlineSingleChar = (leftTrim.count == 1 || rightTrim.count == 1)
        let isBottomAllCapsTitleRow = lb.minY >= 0.70 && rb.minY >= 0.70
            && isAllCapsLatin(leftTrim) && isAllCapsLatin(rightTrim)
        let leftLastToken = leftTrim.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? leftTrim
        let rightFirstToken = rightTrim.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? rightTrim
        let bothEdgeAllCaps = leftLastToken.count >= 2 && leftLastToken.count <= 10
            && rightFirstToken.count >= 2 && rightFirstToken.count <= 10
            && leftLastToken.contains(where: \.isLetter)
            && rightFirstToken.contains(where: \.isLetter)
            && leftLastToken.allSatisfy({ !$0.isLetter || $0.isUppercase })
            && rightFirstToken.allSatisfy({ !$0.isLetter || $0.isUppercase })
        let isKnownAllCapsPair: Bool = {
            guard bothEdgeAllCaps else { return false }
            let pair = "\(leftLastToken.lowercased()) \(rightFirstToken.lowercased())"
            return [
                "1p mode", "vs mode", "new game", "high score", "total high", "time attack",
                "stage select", "mode select", "world map", "player select", "press start",
                "game over", "story mode", "action mode", "1p game", "sound test",
                "free play", "bonus game", "training mode", "character select",
            ].contains(pair)
        }()
        let leftLastLower = leftLastToken.trimmingCharacters(in: .punctuationCharacters).lowercased()
        let isHUDMetricLabel = [
            "hp", "mp", "sp", "lv", "lvl", "level", "exp", "ap", "gp", "tp", "pp",
            "atk", "def", "mag", "spd", "time", "score", "pts", "pt", "max", "min", "no",
        ].contains(leftLastLower)
        let isShortListIndex = rightTrim.count <= 2
            && !rightTrim.isEmpty
            && rightTrim.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
            && !isHUDMetricLabel
        let leftEndsSentenceOrColon = leftTrim.last.map { ":.!?".contains($0) } ?? false
        let isLowercaseContinuation = (rightTrim.first?.isLowercase ?? false)
            && !leftEndsSentenceOrColon
            && leftTrim.count >= 2
            && !bothEdgeAllCaps
        let maxWordGap: CGFloat
        if isShortListIndex {
            // Keep labeled non-HUD slots unified ("Slot" + "1", "FloatEye" + "3") across pixel kerning gaps.
            maxWordGap = min(0.085, max(avgH * 2.15, 0.056))
        } else if isPureNumericOrCounter(rightTrim) {
            maxWordGap = max(minH * 0.90, 0.020)
        } else if isLowercaseContinuation {
            // Keep lowercase prose continuations unified even on 2D menus upscaled on textured3D quads
            // (e.g. PS1 FF4 "Start a" + "new game.").
            maxWordGap = min(0.105, max(avgH * 2.55, 0.088))
        } else if isInlineSingleChar {
            // Preserve inline controller button letters ("Press" + "Y" + "Button", "Press" + "B" + "Button").
            maxWordGap = min(0.085, max(avgH * 1.95, 0.048))
        } else if isBottomAllCapsTitleRow {
            // Keep wide-spaced title/copyright lines unified ("ALL" + "RIGHTS RESERVED").
            maxWordGap = min(0.105, max(avgH * 2.30, 0.062))
        } else if isKnownAllCapsPair {
            // Keep retro ALL-CAPS commands/headers unified even with slightly wider pixel-font kerning
            // (`TOTAL` + `HIGH SCORE`, `1P` + `MODE`, `VS` + `MODE`).
            maxWordGap = min(0.095, max(avgH * 2.60, 0.072))
        } else if bothEdgeAllCaps && lb.minY < 0.65 {
            // Prevent adjacent ALL-CAPS character portrait cells ("MARIO" | "DK", "YOSHI" | "KIRBY" | "FOX")
            // from chaining together horizontally across portrait gutters.
            maxWordGap = min(0.017, avgH * 0.52)
        } else {
            maxWordGap = min(0.068, max(avgH * 1.85, 0.048))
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

        // Next line must sit strictly below previous line (allowing generously padded retro OCR boxes
        // to overlap up to 60% vertically as long as centers clearly advance downward).
        let verticalGap = nb.minY - pb.maxY
        guard nb.midY > pb.midY + minH * 0.30, verticalGap >= -minH * 0.60 else { return false }
        let prevTrimForGap = previousLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextTrimForGap = nextLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLeftAlignedRetroProseWrap = abs(clusterUnion.minX - nb.minX) <= max(options.minHorizontalOverlapOrMargin, 0.05)
            && maxH <= 0.055
            && (endsWithContinuationCue(prevTrimForGap)
                || startsWithLowercaseContinuation(nextTrimForGap)
                || startsWithDialogueSpeakerPrefix(prevTrimForGap)
                || startsWithDialogueSpeakerPrefix(nextTrimForGap)
                || (!endsWithSentenceTerminator(prevTrimForGap) && pb.width >= 0.28))
        let effectiveGapFactor = isLeftAlignedRetroProseWrap
            ? max(options.maxVerticalGapFactor, 1.85)
            : options.maxVerticalGapFactor
        let maxAllowedGap = maxH * effectiveGapFactor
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

        // Guard against merging distinct left/right columns with zero overlap (except 2-line titles).
        if isStaggeredTitlePair(previousLine, nextLine) || isCompoundTopTitlePair(previousLine, nextLine) {
            return true
        }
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

    private static let buttonProtectVerbs: Set<String> = [
        "press", "hold", "push", "tap", "hit", "release", "use",
    ]
    private static let buttonFollowerNouns: Set<String> = [
        "button", "key", "pad",
    ]
    private static let protectedMultiLetterButtons: Set<String> = [
        "START", "SELECT", "HOME", "OPTIONS", "SHARE", "PLUS", "MINUS",
        "L1", "L2", "R1", "R2", "ZL", "ZR",
    ]
    private static let singleLetterButtons: Set<String> = ["A", "B", "X", "Y", "L", "R", "Z"]

    private static func buttonPlaceholderSentinel(for upperButton: String) -> String {
        switch upperButton {
        case "L1": return "QLONEQ"
        case "L2": return "QLTWOQ"
        case "R1": return "QRONEQ"
        case "R2": return "QRTWOQ"
        default: return "Q\(upperButton)Q"
        }
    }

    private static func splitWordPunctuation(_ token: String) -> (leading: String, core: String, trailing: String) {
        let punct = CharacterSet.punctuationCharacters
        var start = token.startIndex
        while start < token.endIndex, token[start].unicodeScalars.allSatisfy({ punct.contains($0) }) {
            start = token.index(after: start)
        }
        var end = token.endIndex
        while end > start {
            let prev = token.index(before: end)
            if token[prev].unicodeScalars.allSatisfy({ punct.contains($0) }) {
                end = prev
            } else {
                break
            }
        }
        return (String(token[..<start]), String(token[start..<end]), String(token[end...]))
    }

    /// Protects controller button names (`START`, `SELECT`, `B Button`, `Y Button`, etc.) before
    /// neural machine translation so Apple Translation never translates `"START Button"` as
    /// `"DÉMARRER Bouton"` or `"Y Button"` as `"la lettre Y Bouton"`.
    public static func protectButtonPromptsForTranslation(
        _ text: String,
        sourceLanguage: String?,
        targetLanguage: String
    ) -> (query: String, tokens: [(placeholder: String, original: String)]) {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard targetNorm != "en" else { return (text, []) }
        if let sourceLanguage {
            let srcNorm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
            guard srcNorm == "en" || srcNorm == "auto" else { return (text, []) }
        }

        let rawWords = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !rawWords.isEmpty else { return (text, []) }

        var parts = rawWords.map(splitWordPunctuation)
        var protectedTokens: [(placeholder: String, original: String)] = []
        var seenPlaceholders = Set<String>()

        for i in parts.indices {
            let core = parts[i].core
            guard !core.isEmpty else { continue }
            let upper = core.uppercased()
            guard protectedMultiLetterButtons.contains(upper) else { continue }

            let nextCoreLower = (i + 1 < parts.count) ? parts[i + 1].core.lowercased() : ""
            let prevCoreLower = (i > 0) ? parts[i - 1].core.lowercased() : ""
            let prevTwoLower = (i >= 2) ? parts[i - 2].core.lowercased() : ""

            let followedByButtonNoun = parts[i].trailing.isEmpty && buttonFollowerNouns.contains(nextCoreLower)
            let precededByVerb = buttonProtectVerbs.contains(prevCoreLower)
                || (prevCoreLower == "the" && buttonProtectVerbs.contains(prevTwoLower))
            let isUnambiguousButton = ["START", "SELECT", "L1", "L2", "R1", "R2", "ZL", "ZR"].contains(upper)
            let wasUppercase = (core == upper)

            if followedByButtonNoun || (precededByVerb && (wasUppercase || isUnambiguousButton)) {
                let sentinel = buttonPlaceholderSentinel(for: upper)
                parts[i] = (parts[i].leading, sentinel, parts[i].trailing)
                if seenPlaceholders.insert(sentinel).inserted {
                    protectedTokens.append((placeholder: sentinel, original: upper))
                }
            }
        }

        // Rebuild words while inserting "the" in "<verb> <BUTTON> button" -> "<verb> the <BUTTON> button"
        // so Apple Translation outputs natural French ("Appuyez sur le bouton B" instead of "la lettre Y Bouton").
        var rebuilt: [String] = []
        rebuilt.reserveCapacity(parts.count + 2)
        var idx = 0
        while idx < parts.count {
            let curr = parts[idx]
            let currLower = curr.core.lowercased()
            if idx + 2 < parts.count,
               curr.trailing.isEmpty,
               buttonProtectVerbs.contains(currLower)
            {
                let mid = parts[idx + 1]
                let nxt = parts[idx + 2]
                let isPlaceholderButton = seenPlaceholders.contains(mid.core)
                let isSingleBtn = singleLetterButtons.contains(mid.core)
                if mid.leading.isEmpty, mid.trailing.isEmpty,
                   (isPlaceholderButton || isSingleBtn),
                   nxt.leading.isEmpty,
                   nxt.core.lowercased() == "button"
                {
                    rebuilt.append("\(curr.leading)\(curr.core)\(curr.trailing)")
                    rebuilt.append("the")
                    rebuilt.append(mid.core)
                    rebuilt.append("button\(nxt.trailing)")
                    idx += 3
                    continue
                }
            }
            rebuilt.append("\(curr.leading)\(curr.core)\(curr.trailing)")
            idx += 1
        }

        return (rebuilt.joined(separator: " "), protectedTokens)
    }

    /// Restores protected controller button placeholders after translation and fixes residual
    /// English noun-before-headword order in French (`"le START bouton"` -> `"le bouton START"`,
    /// `"sur la lettre Y Bouton"` -> `"sur le bouton Y"`).
    public static func restoreProtectedButtonTokens(
        in translated: String,
        tokens: [(placeholder: String, original: String)],
        targetLanguage: String
    ) -> String {
        var out = translated
        for pair in tokens {
            if let regex = try? NSRegularExpression(
                pattern: NSRegularExpression.escapedPattern(for: pair.placeholder),
                options: [.caseInsensitive]
            ) {
                let nsRange = NSRange(out.startIndex..<out.endIndex, in: out)
                out = regex.stringByReplacingMatches(
                    in: out,
                    options: [],
                    range: nsRange,
                    withTemplate: pair.original
                )
            }
        }

        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        if targetNorm == "fr" {
            let buttonUnion = (Array(protectedMultiLetterButtons) + Array(singleLetterButtons))
                .sorted { $0.count > $1.count }
                .joined(separator: "|")

            // Fix "sur la lettre Y Bouton" / "de la lettre B bouton" -> "sur le bouton Y" / "du bouton B".
            if let rxSurLettre = try? NSRegularExpression(
                pattern: "\\b(sur|dans|avec|sans|pour|par)\\s+la\\s+lettre\\s+(\(buttonUnion))\\s+[Bb]outon\\b"
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxSurLettre.stringByReplacingMatches(in: out, range: range, withTemplate: "$1 le bouton $2")
            }
            if let rxDeLaLettre = try? NSRegularExpression(
                pattern: "\\bde\\s+la\\s+lettre\\s+(\(buttonUnion))\\s+[Bb]outon\\b"
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxDeLaLettre.stringByReplacingMatches(in: out, range: range, withTemplate: "du bouton $1")
            }
            if let rxALaLettre = try? NSRegularExpression(
                pattern: "\\bà\\s+la\\s+lettre\\s+(\(buttonUnion))\\s+[Bb]outon\\b"
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxALaLettre.stringByReplacingMatches(in: out, range: range, withTemplate: "au bouton $1")
            }
            if let rxLaLettreAlone = try? NSRegularExpression(
                pattern: "\\bla\\s+lettre\\s+(\(buttonUnion))\\s+[Bb]outon\\b"
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxLaLettreAlone.stringByReplacingMatches(in: out, range: range, withTemplate: "le bouton $1")
            }
            // Fix "le START bouton" / "du B bouton" / "au Y bouton" -> "le bouton START" / "du bouton B".
            if let rxArticleBtn = try? NSRegularExpression(
                pattern: "\\b(le|du|au|un)\\s+(\(buttonUnion))\\s+[Bb]outon\\b",
                options: [.caseInsensitive]
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxArticleBtn.stringByReplacingMatches(in: out, range: range, withTemplate: "$1 bouton $2")
            }
            // Fix remaining "<BTN> Bouton" (without "bouton " immediately before) -> "bouton <BTN>".
            if let rxBareBtn = try? NSRegularExpression(
                pattern: "(?<!bouton\\s)\\b(\(buttonUnion))\\s+[Bb]outon\\b"
            ) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = rxBareBtn.stringByReplacingMatches(in: out, range: range, withTemplate: "bouton $1")
            }
        }

        while out.contains("  ") {
            out = out.replacingOccurrences(of: "  ", with: " ")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let frenchFormalMarkers: Set<String> = [
        "vous", "votre", "vos", "monsieur", "madame", "mademoiselle",
        "seigneur", "maître", "capitaine", "messire",
    ]
    private static let englishFormalHonorifics: Set<String> = [
        "sir", "lord", "lady", "master", "mistress", "madam", "captain", "general", "commander", "elder",
    ]
    private static let tutoiementToVouvoiementPairs: [(tu: String, vous: String)] = [
        ("Es-tu ", "Êtes-vous "), ("es-tu ", "êtes-vous "),
        ("As-tu ", "Avez-vous "), ("as-tu ", "avez-vous "),
        ("Veux-tu ", "Voulez-vous "), ("veux-tu ", "voulez-vous "),
        ("Peux-tu ", "Pouvez-vous "), ("peux-tu ", "pouvez-vous "),
        ("Vas-tu ", "Allez-vous "), ("vas-tu ", "allez-vous "),
        ("Sais-tu ", "Savez-vous "), ("sais-tu ", "savez-vous "),
        ("Dois-tu ", "Devez-vous "), ("dois-tu ", "devez-vous "),
        ("Viens-tu ", "Venez-vous "), ("viens-tu ", "venez-vous "),
        ("Comprends-tu ", "Comprenez-vous "), ("comprends-tu ", "comprenez-vous "),
    ]

    private static let possessiveTuToVousPairs: [(pattern: String, replacement: String)] = [
        ("\\btes\\b", "vos"),
        ("\\bTes\\b", "Vos"),
        ("\\bton\\b", "votre"),
        ("\\bTon\\b", "Votre"),
        ("\\bta\\b", "votre"),
        ("\\bTa\\b", "Votre"),
    ]

    /// Harmonizes tutoiement/vouvoiement register inside and across segments of the same French dialogue
    /// block when formal address (`"Monsieur"`, `"vous"`, `"votre"`, `"Sir"`) is present, eliminating
    /// jarring register switches like `"Es-tu réveillé ? / Monsieur ..."` or `"votre sac ? Appelons tes parents."`.
    public static func harmonizeDialogueBlockRegister(
        sourceSegments: [String],
        translatedSegments: [String],
        targetLanguage: String
    ) -> [String] {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard targetNorm == "fr",
              !translatedSegments.isEmpty,
              sourceSegments.count == translatedSegments.count
        else {
            return translatedSegments
        }

        func words(in text: String) -> [String] {
            text.lowercased().split { !$0.isLetter }.map(String.init)
        }

        let hasFormalContext = zip(sourceSegments, translatedSegments).contains { src, tr in
            let trWords = words(in: tr)
            if trWords.contains(where: { frenchFormalMarkers.contains($0) }) {
                return true
            }
            let srcWords = words(in: src)
            return srcWords.contains(where: { englishFormalHonorifics.contains($0) })
        }
        guard hasFormalContext else { return translatedSegments }

        var pass1 = zip(sourceSegments, translatedSegments).map { src, tr -> String in
            let srcWords = words(in: src)
            guard srcWords.contains("you") || srcWords.contains("your") else {
                return tr
            }
            var out = tr
            for pair in tutoiementToVouvoiementPairs {
                if out.hasPrefix(pair.tu) {
                    out = pair.vous + out.dropFirst(pair.tu.count)
                }
                for sep in [". ", "! ", "? ", "\n"] {
                    let needle = sep + pair.tu
                    if out.contains(needle) {
                        out = out.replacingOccurrences(of: needle, with: sep + pair.vous)
                    }
                }
            }
            // Harmonize same-segment `"Et toi ? Vous..."` clashes when the same segment already uses explicit vouvoiement.
            let segWords = words(in: out)
            if segWords.contains("vous") || segWords.contains("votre") || segWords.contains("vos") {
                for (tuPhrase, vousPhrase) in [("Et toi ?", "Et vous ?"), ("Et toi?", "Et vous ?"), ("et toi ?", "et vous ?"), ("et toi?", "et vous ?")] {
                    if out.contains(tuPhrase) {
                        out = out.replacingOccurrences(of: tuPhrase, with: vousPhrase)
                    }
                }
            }
            return out
        }

        let joinedBlock = pass1.joined(separator: " ")
        let hasFamiliarPronoun: Bool = {
            if let rx = try? NSRegularExpression(
                pattern: "\\b(tu|toi|te)\\b|\\bt['’](?=[a-zàâäéèêëîïôöùûüç])",
                options: [.caseInsensitive]
            ) {
                let nsRange = NSRange(joinedBlock.startIndex..<joinedBlock.endIndex, in: joinedBlock)
                return rx.firstMatch(in: joinedBlock, range: nsRange) != nil
            }
            return false
        }()
        guard !hasFamiliarPronoun else { return pass1 }

        for idx in pass1.indices {
            let srcWords = words(in: sourceSegments[idx])
            guard srcWords.contains("your") else { continue }
            var out = pass1[idx]
            for pair in possessiveTuToVousPairs {
                if let rx = try? NSRegularExpression(pattern: pair.pattern) {
                    let nsRange = NSRange(out.startIndex..<out.endIndex, in: out)
                    out = rx.stringByReplacingMatches(in: out, range: nsRange, withTemplate: pair.replacement)
                }
            }
            pass1[idx] = out
        }
        return pass1
    }

    private static let knownValidShortTwoLetterWords: Set<String> = [
        "to", "in", "on", "at", "of", "or", "is", "be", "go", "do", "no", "up",
        "by", "my", "we", "he", "me", "us", "so", "it", "if", "as", "an", "am", "ok",
    ]
    private static let knownPartialWordStubs: Set<String> = [
        "al", "yo", "fir", "recov", "recove", "stren", "streng", "peopl", "mons",
        "crea", "ent", "can", "estab", "peac", "destr",
    ]

    /// Trims trailing unfinished typewriter fragments ONLY when a dialogue frame was captured while
    /// actively typing (`capturedWhileStillMoving == true`), keeping complete settled clauses clean
    /// and never chopping static dialogue or comma-terminated pages.
    public static func trimUnfinishedTypewriterTail(in block: RBGroupedTextBlock) -> RBGroupedTextBlock? {
        func isClosedSegment(_ text: String) -> Bool {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return false }
            if endsWithSentenceTerminator(t) || t.hasSuffix(":") || t.hasSuffix("：") {
                return true
            }
            return false
        }

        if block.segments.count >= 2 {
            var kept = block.segments
            while let last = kept.last, !isClosedSegment(last.text) {
                kept.removeLast()
            }
            if !kept.isEmpty && kept.count < block.segments.count {
                let normalizedSegments = kept.enumerated().map { idx, seg in
                    RBStructuredTextSegment(
                        leadingMarker: seg.leadingMarker,
                        text: seg.text,
                        trailingSeparator: (idx < kept.count - 1) ? seg.trailingSeparator : "",
                        screenNormalizedBox: seg.screenNormalizedBox
                    )
                }
                let rebuiltText = normalizedSegments.map { $0.leadingMarker + $0.text + $0.trailingSeparator }.joined()
                var unionScreenBox = CGRect.null
                for seg in normalizedSegments {
                    if let sb = seg.screenNormalizedBox {
                        unionScreenBox = unionScreenBox.isNull ? sb : unionScreenBox.union(sb)
                    }
                }
                let finalScreenBox = unionScreenBox.isNull ? block.screenNormalizedBox : unionScreenBox
                let finalOverlayBox = mapScreenBoxToOverlay(screenBox: finalScreenBox, screenOutputRect: block.screenOutputRect)
                let srcScaleX = block.screenNormalizedBox.width > 0.001
                    ? block.sourceNormalizedBox.width / block.screenNormalizedBox.width
                    : 1.0
                let srcScaleY = block.screenNormalizedBox.height > 0.001
                    ? block.sourceNormalizedBox.height / block.screenNormalizedBox.height
                    : 1.0
                let finalSourceBox = unionScreenBox.isNull ? block.sourceNormalizedBox : CGRect(
                    x: block.sourceNormalizedBox.minX + (finalScreenBox.minX - block.screenNormalizedBox.minX) * srcScaleX,
                    y: block.sourceNormalizedBox.minY + (finalScreenBox.minY - block.screenNormalizedBox.minY) * srcScaleY,
                    width: finalScreenBox.width * srcScaleX,
                    height: finalScreenBox.height * srcScaleY
                )
                return RBGroupedTextBlock(
                    id: block.id,
                    text: rebuiltText,
                    averageConfidence: block.averageConfidence,
                    screenNormalizedBox: finalScreenBox,
                    overlayNormalizedBox: finalOverlayBox,
                    screenIndex: block.screenIndex,
                    screenOutputRect: block.screenOutputRect,
                    lineCount: max(1, normalizedSegments.count),
                    sourceNormalizedBox: finalSourceBox,
                    segments: normalizedSegments,
                    textAlignment: block.textAlignment,
                    qualityScore: block.qualityScore,
                    menuGroupID: block.menuGroupID
                )
            } else if kept.isEmpty {
                // Fall through to single-string check on the original text so a completely unclosed
                // multi-line typewriter fragment like "Now, al" returns nil rather than junk.
                let fallbackSingle = RBGroupedTextBlock(
                    id: block.id,
                    text: block.text,
                    averageConfidence: block.averageConfidence,
                    screenNormalizedBox: block.screenNormalizedBox,
                    overlayNormalizedBox: block.overlayNormalizedBox,
                    screenIndex: block.screenIndex,
                    screenOutputRect: block.screenOutputRect,
                    lineCount: block.lineCount,
                    sourceNormalizedBox: block.sourceNormalizedBox,
                    segments: [RBStructuredTextSegment(text: block.text, screenNormalizedBox: block.screenNormalizedBox)],
                    textAlignment: block.textAlignment,
                    qualityScore: block.qualityScore,
                    menuGroupID: block.menuGroupID
                )
                return trimUnfinishedTypewriterTail(in: fallbackSingle)
            }
        }

        let trimmed = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if endsWithSentenceTerminator(trimmed) || trimmed.hasSuffix(":") || trimmed.hasSuffix("：") {
            return block
        }

        // Find the last complete sentence boundary followed by trailing partial typewriter text
        // (e.g. "...faith in you. But fir" -> "...faith in you.").
        var lastBoundaryCut: String.Index?
        let terminators: Set<Character> = [".", "!", "?", "。", "！", "？", "…"]
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            if terminators.contains(ch) {
                let nextIdx = trimmed.index(after: idx)
                if nextIdx < trimmed.endIndex, trimmed[nextIdx].isWhitespace {
                    let prefixCandidate = String(trimmed[...idx])
                    if !endsWithEllipsisOrAbbreviation(prefixCandidate) || ch == "…" {
                        lastBoundaryCut = idx
                    }
                }
            }
            idx = trimmed.index(after: idx)
        }
        if let cut = lastBoundaryCut {
            let prefix = String(trimmed[...cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !prefix.isEmpty {
                // Shrink the overlay/source box proportionally when trimming trailing unfinished line(s)
                // of a multi-line block so the trimmed lower line is never covered in solid black with no translation.
                let newLineCount = max(1, block.lineCount - 1)
                let trimmedScreenBox: CGRect
                let trimmedOverlayBox: CGRect
                let trimmedSourceBox: CGRect
                if block.lineCount >= 2 {
                    let charFrac = CGFloat(prefix.count) / CGFloat(max(1, trimmed.count))
                    let minLineFrac = CGFloat(1.0) / CGFloat(block.lineCount)
                    let maxKeptFrac = CGFloat(newLineCount) / CGFloat(block.lineCount)
                    let heightFrac = min(maxKeptFrac, max(minLineFrac, charFrac))
                    trimmedScreenBox = CGRect(
                        x: block.screenNormalizedBox.origin.x,
                        y: block.screenNormalizedBox.origin.y,
                        width: block.screenNormalizedBox.width,
                        height: max(0.015, block.screenNormalizedBox.height * heightFrac)
                    )
                    trimmedOverlayBox = mapScreenBoxToOverlay(screenBox: trimmedScreenBox, screenOutputRect: block.screenOutputRect)
                    trimmedSourceBox = CGRect(
                        x: block.sourceNormalizedBox.origin.x,
                        y: block.sourceNormalizedBox.origin.y,
                        width: block.sourceNormalizedBox.width,
                        height: max(0.015, block.sourceNormalizedBox.height * heightFrac)
                    )
                } else {
                    trimmedScreenBox = block.screenNormalizedBox
                    trimmedOverlayBox = block.overlayNormalizedBox
                    trimmedSourceBox = block.sourceNormalizedBox
                }
                return RBGroupedTextBlock(
                    id: block.id,
                    text: prefix,
                    averageConfidence: block.averageConfidence,
                    screenNormalizedBox: trimmedScreenBox,
                    overlayNormalizedBox: trimmedOverlayBox,
                    screenIndex: block.screenIndex,
                    screenOutputRect: block.screenOutputRect,
                    lineCount: newLineCount,
                    sourceNormalizedBox: trimmedSourceBox,
                    segments: [RBStructuredTextSegment(text: prefix, screenNormalizedBox: trimmedScreenBox)],
                    textAlignment: block.textAlignment,
                    qualityScore: block.qualityScore,
                    menuGroupID: block.menuGroupID
                )
            }
        }

        // No closed sentence yet: drop obvious mid-word/short typewriter stubs (`"Please"`, `"Now, al"`, `"so that we m"`).
        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let lastCleanLower = (words.last ?? trimmed)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{}"))
            .lowercased()
        let isMidWordStub = (lastCleanLower.count == 1 && !["i", "a"].contains(lastCleanLower))
            || (lastCleanLower.count == 2 && !knownValidShortTwoLetterWords.contains(lastCleanLower))
            || knownPartialWordStubs.contains(lastCleanLower)
        let isTinyDialogueOpener = words.count <= 2 && trimmed.count <= 14 && block.screenNormalizedBox.minY >= 0.45 && block.menuGroupID == nil
        if isMidWordStub || isTinyDialogueOpener {
            return nil
        }
        return block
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
