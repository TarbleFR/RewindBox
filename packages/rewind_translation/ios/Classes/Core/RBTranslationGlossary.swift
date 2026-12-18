import Foundation

/// Contextual & per-game UI glossary for standalone game labels and menus.
///
/// Design invariants:
/// - Applies ONLY to short standalone UI labels/commands (never rewrites words inside narrative dialogues).
/// - Never acts as a global word blacklist: ambiguous proper names (e.g. `Link`, `Fox`) are protected
///   strictly by roster/portrait screen context or per-game portrait context, while `"link"` and `"fox"`
///   in ordinary dialogue sentences translate normally.
/// - Context-scoped terms (e.g. `"Stock"` -> `"Vies"` in fighting/lives menus) are isolated by
///   `(languagePair, gameScope, screenContext)` so RPG shops/inventories stay unaffected.
public enum RBTranslationGlossary {
    public struct Context: Sendable, Equatable {
        public let gameId: String?
        public let gameTitle: String?
        public let isMenuOrShortLabel: Bool
        public let screenSiblingTexts: [String]

        public init(
            gameId: String? = nil,
            gameTitle: String? = nil,
            isMenuOrShortLabel: Bool = false,
            screenSiblingTexts: [String] = []
        ) {
            self.gameId = gameId
            self.gameTitle = gameTitle
            self.isMenuOrShortLabel = isMenuOrShortLabel
            self.screenSiblingTexts = screenSiblingTexts
        }
    }

    /// Returns a stable canonical scope token for per-game cache isolation (`"global"` when unknown).
    public static func gameScopeKey(gameId: String?, gameTitle: String?) -> String {
        let raw = (gameTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? gameTitle : nil)
            ?? (gameId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? gameId : nil)
            ?? ""
        let lower = raw.lowercased()
        guard !lower.isEmpty else { return "global" }
        var out = ""
        out.reserveCapacity(min(lower.count, 32))
        var prevUnderscore = false
        for scalar in lower.unicodeScalars {
            if (scalar.value >= 0x61 && scalar.value <= 0x7A) || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                out.unicodeScalars.append(scalar)
                prevUnderscore = false
            } else if !prevUnderscore && !out.isEmpty {
                out.append("_")
                prevUnderscore = true
            }
            if out.count >= 32 { break }
        }
        let cleaned = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return cleaned.isEmpty ? "global" : cleaned
    }

    private static func normalizeLookupKey(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading cursor/chevron symbols and trailing label colons/OCR specks (`STOCK :`, `LEVEL :`, `◀◀ BACK`, `OPTION!`).
        let trimSet = CharacterSet(charactersIn: ":：.!?;▶►▸▷▻•●○◆◇<>◀◄«» ")
        trimmed = trimmed.trimmingCharacters(in: trimSet)
        let collapsed = RBTranslationCache.normalizeTextForKey(trimmed)
        return collapsed.lowercased()
    }

    private static func isSmashOrStockLivesContext(_ context: Context) -> Bool {
        let combinedGame = "\(context.gameId ?? "") \(context.gameTitle ?? "")".lowercased()
        if combinedGame.contains("smash") || combinedGame.contains("nalj") || combinedGame.contains("nale") || combinedGame.contains("nalp") {
            return true
        }
        // Generic fighting/character-select screen cues: `level` + (`easy`/`normal`/`hard`/`very easy`/`very hard`/`time`/`1 player`/`vs`).
        let siblingKeys = Set(context.screenSiblingTexts.map(normalizeLookupKey))
        let hasLevel = siblingKeys.contains("level") || siblingKeys.contains("niveau")
        let hasDifficultyOrMode = siblingKeys.contains("easy")
            || siblingKeys.contains("normal")
            || siblingKeys.contains("hard")
            || siblingKeys.contains("very easy")
            || siblingKeys.contains("very hard")
            || siblingKeys.contains("1 player game")
            || siblingKeys.contains("1playergame")
            || siblingKeys.contains("1p mode")
            || siblingKeys.contains("vs mode")
            || siblingKeys.contains("back")
        return hasLevel && hasDifficultyOrMode
    }

    private static let smashRosterNames: Set<String> = [
        "mario", "dk", "donkey kong", "link", "samus", "yoshi", "kirby", "fox", "pikachu",
        "luigi", "ness", "captain falcon", "c. falcon", "jigglypuff", "purin",
    ]

    /// Returns true ONLY when `text` is a standalone proper name inside an active roster/game context
    /// (never inside multi-word dialogue sentences, and never as a global blacklist on unrelated games).
    public static func isStandaloneProtectedName(_ text: String, context: Context) -> Bool {
        guard context.isMenuOrShortLabel else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 18 else { return false }
        if trimmed.contains(where: { ".!?。！？".contains($0) }) { return false }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= 1 && words.count <= 2 else { return false }

        let key = normalizeLookupKey(trimmed)
        guard smashRosterNames.contains(key) else { return false }

        let combinedGame = "\(context.gameId ?? "") \(context.gameTitle ?? "")".lowercased()
        if combinedGame.contains("smash") {
            return true
        }
        // Even without game metadata, protect when 2+ sibling labels on the same screen are also roster names.
        let matchingSiblings = context.screenSiblingTexts.reduce(into: 0) { count, sibling in
            if smashRosterNames.contains(normalizeLookupKey(sibling)) {
                count += 1
            }
        }
        return matchingSiblings >= 3
    }

    /// Universal standalone English -> French UI command phrases that neural MT frequently renders
    /// awkwardly (`1P Mode` -> `Mode 1P`, `Total High Score` -> `Score élevé total`) or leaves
    /// unchanged (`Option` -> `Option`). Never matches multi-word prose sentences.
    private static let universalUIEnToFr: [String: String] = [
        "mode select": "Sélection du mode",
        "1p mode": "Mode solo",
        "1 player mode": "Mode solo",
        "1 player game": "Mode solo",
        "1playergame": "Mode solo",
        "1p game": "Mode solo",
        "action mode": "Mode action",
        "story mode": "Mode histoire",
        "vs mode": "Mode VS",
        "vs. mode": "Mode VS",
        "versus mode": "Mode VS",
        "option": "Options",
        "data": "Données",
        "characters": "Personnages",
        "character": "Personnage",
        "character select": "Sélection du personnage",
        "backup clear": "Effacer sauvegarde",
        "vs record": "Records VS",
        "vs. record": "Records VS",
        "sound stereo/mono": "Son stéréo/mono",
        "back": "Retour",
        "load": "Charger",
        "save info": "Infos sauvegarde",
        "memo": "Mémo",
        "total high score": "Meilleur score total",
        "high score": "Meilleur score",
        "time attack": "Contre-la-montre",
        "free play": "Jeu libre",
        "sound test": "Test sonore",
        "stage select": "Sélection du niveau",
        "main menu": "Menu principal",
        "title screen": "Écran titre",
        "press start": "Appuyez sur START",
        "press start button": "Appuyez sur START",
        "press any button": "Appuyez sur un bouton",
        "press any key": "Appuyez sur une touche",
        "game over": "Fin de partie",
        "load game": "Charger une partie",
        "save game": "Sauvegarder",
        "quit game": "Quitter le jeu",
        "exit game": "Quitter le jeu",
        "return to title": "Retour au titre",
        "difficulty": "Difficulté",
        "controls": "Commandes",
        "resume": "Reprendre",
        "retry": "Réessayer",
        "slot": "Emplacement",
    ]

    /// Looks up a clean contextual UI translation for a short standalone command/label.
    /// Returns `nil` for dialogue sentences or unrecognized labels so Apple Translation handles them normally.
    public static func lookupContextualUI(
        text: String,
        sourceLanguage: String?,
        targetLanguage: String,
        context: Context
    ) -> String? {
        guard context.isMenuOrShortLabel else { return nil }
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard targetNorm == "fr" else { return nil }
        if let sourceLanguage {
            let srcNorm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
            guard srcNorm == "en" || srcNorm == "auto" else { return nil }
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32 else { return nil }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count >= 1 && words.count <= 4 else { return nil }
        let bodyBeforeFinalPunct = trimmed.last.map({ ".!?。！？".contains($0) }) == true
            ? String(trimmed.dropLast())
            : trimmed
        if bodyBeforeFinalPunct.contains(where: { ".!?。！？".contains($0) }) {
            return nil
        }
        if bodyBeforeFinalPunct != trimmed && words.count > 2 {
            return nil
        }

        let key = normalizeLookupKey(trimmed)
        guard !key.isEmpty else { return nil }

        // Per-game / fighting-lives context override: "Stock" -> "Vies" ONLY in stock-lives context.
        if key == "stock", isSmashOrStockLivesContext(context) {
            return "Vies"
        }

        if let universal = universalUIEnToFr[key] {
            return universal
        }
        return nil
    }

    private static let retroConfusableCharPairs: Set<String> = [
        "be", "bs", "br", "bp", "bd", "bh", "b8",
        "ef", "ec", "eo", "ea",
        "cg", "co", "od", "oq", "o0", "oa",
        "il", "i1", "it", "ij", "l1", "lt",
        "ty", "tf", "tr",
        "vy", "vu", "un", "ua",
        "mn", "mh", "mw", "nh", "nr",
        "kr", "kh", "kx", "pr", "pf",
        "s5", "gq", "g9", "da",
    ]

    /// Returns true when two ASCII lowercase words differ by exactly one retro pixel-font
    /// visually confusable glyph substitution (e.g. `E↔B`, `S↔B`, `m↔n`, `I↔l`, `O↔D`)
    /// or one `rn↔m` ligature confusion (`merno` ↔ `memo`).
    public static func isSingleConfusableRetroGlyphDiff(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.lowercased().utf8)
        let b = Array(rhs.lowercased().utf8)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return false }

        if a.count == b.count {
            var diffIdx: Int?
            for i in 0..<a.count where a[i] != b[i] {
                if diffIdx != nil { return false }
                diffIdx = i
            }
            guard let idx = diffIdx else { return false }
            let c1 = Character(UnicodeScalar(a[idx]))
            let c2 = Character(UnicodeScalar(b[idx]))
            let pair1 = "\(c1)\(c2)"
            let pair2 = "\(c2)\(c1)"
            return retroConfusableCharPairs.contains(pair1) || retroConfusableCharPairs.contains(pair2)
        }

        // Single `rn` <-> `m` pixel-font ligature confusion (e.g. `merno` <-> `memo`).
        let longer = a.count > b.count ? lhs.lowercased() : rhs.lowercased()
        let shorter = a.count > b.count ? rhs.lowercased() : lhs.lowercased()
        guard longer.count == shorter.count + 1 else { return false }
        var searchStart = longer.startIndex
        while let range = longer.range(of: "rn", range: searchStart..<longer.endIndex) {
            var candidate = longer
            candidate.replaceSubrange(range, with: "m")
            if candidate == shorter {
                return true
            }
            searchStart = longer.index(after: range.lowerBound)
        }
        return false
    }

    // Rare foreign musical/loanword tokens accepted by Apple's en_US UITextChecker that never appear
    // as genuine English game menu options (e.g. `"meno"` from retro bitmap `"Memo"`, which Apple MT
    // otherwise translates from Italian as `"Moins"`).
    private static let nonEnglishMenuLoanwords: Set<String> = [
        "meno",
    ]

    /// Recovers a short standalone single-word UI menu label corrupted by a single retro pixel-font
    /// glyph confusion (e.g. `"Memo"` misread as `"Meno"` / `"Merno"` -> `"Mémo"` instead of `"Moins"`),
    /// strictly requiring the OCR token NOT to be a valid dictionary word in the source language so real
    /// English menu words (`"menu"`, `"more"`, `"move"`, `"load"`, `"save"`, `"back"`) are never altered.
    public static func lookupFuzzyConfusableUI(
        text: String,
        sourceLanguage: String?,
        targetLanguage: String,
        context: Context,
        isKnownSourceWord: (String) -> Bool
    ) -> String? {
        guard context.isMenuOrShortLabel else { return nil }
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard targetNorm == "fr" else { return nil }
        if let sourceLanguage {
            let srcNorm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
            guard srcNorm == "en" || srcNorm == "auto" else { return nil }
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 16 else { return nil }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard words.count == 1 else { return nil }
        let key = normalizeLookupKey(trimmed)
        guard key.count >= 4 && key.count <= 12,
              key.allSatisfy({ $0.isASCII && $0.isLetter }),
              universalUIEnToFr[key] == nil,
              (!isKnownSourceWord(key) || nonEnglishMenuLoanwords.contains(key))
        else {
            return nil
        }

        var matchedValue: String?
        for (glossaryKey, translation) in universalUIEnToFr where !glossaryKey.contains(" ") && !glossaryKey.contains("/") {
            guard glossaryKey.count >= 4,
                  glossaryKey.allSatisfy({ $0.isASCII && $0.isLetter }),
                  isSingleConfusableRetroGlyphDiff(key, glossaryKey)
            else {
                continue
            }
            if matchedValue != nil {
                // Ambiguous match — refuse to guess.
                return nil
            }
            matchedValue = translation
        }
        return matchedValue
    }
}
