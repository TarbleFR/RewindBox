import Foundation

/// Thread-safe persistent store for global defaults and per-game real-time translation preferences.
/// Stored under `Documents/RewindTranslation/settings.json` (never alters ROMs or game saves).
public final class RBTranslationSettingsStore: @unchecked Sendable {
    public static let shared = RBTranslationSettingsStore()

    private struct StorageEnvelope: Codable {
        var version: Int
        var appLocale: String
        var globalDefaults: RBTranslationSettings
        var perGame: [String: RBTranslationSettings]
        var hasCustomizedGlobalDefaults: Bool?
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var envelope: StorageEnvelope

    public init(fileURL: URL? = nil) {
        let resolvedURL = fileURL ?? Self.defaultFileURL()
        self.fileURL = resolvedURL
        self.envelope = Self.loadFromDisk(url: resolvedURL)
    }

    private static func defaultFileURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs
            .appendingPathComponent("RewindTranslation", isDirectory: true)
            .appendingPathComponent("settings.json", isDirectory: false)
    }

    private static func loadFromDisk(url: URL) -> StorageEnvelope {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(StorageEnvelope.self, from: data)
        {
            return StorageEnvelope(
                version: max(decoded.version, 1),
                appLocale: decoded.appLocale,
                globalDefaults: decoded.globalDefaults.clamped(),
                perGame: decoded.perGame.mapValues { $0.clamped() },
                hasCustomizedGlobalDefaults: decoded.hasCustomizedGlobalDefaults ?? true
            )
        }
        return StorageEnvelope(
            version: 1,
            appLocale: RBTranslationLocale.normalizedAppLocale(nil),
            globalDefaults: .defaultSettings,
            perGame: [:],
            hasCustomizedGlobalDefaults: false
        )
    }

    private static func defaultTargetLanguage(forAppLocale locale: String) -> String {
        switch locale {
        case "zh": return "zh-Hans"
        case "zh_Hant": return "zh-Hant"
        default: return RBTranslationSettings.normalizeLanguageCode(locale, allowAuto: false)
        }
    }

    private func persistLocked() {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(envelope) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public static func canonicalGameKey(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var appLocale: String {
        lock.withLock { envelope.appLocale }
    }

    public func setAppLocale(_ locale: String?) {
        let normalized = RBTranslationLocale.normalizedAppLocale(locale)
        lock.withLock {
            var changed = false
            if envelope.appLocale != normalized {
                envelope.appLocale = normalized
                changed = true
            }
            if envelope.hasCustomizedGlobalDefaults != true {
                let syncedTarget = Self.defaultTargetLanguage(forAppLocale: normalized)
                if envelope.globalDefaults.targetLanguage != syncedTarget {
                    envelope.globalDefaults.targetLanguage = syncedTarget
                    changed = true
                }
            }
            guard changed else { return }
            persistLocked()
        }
    }

    public func globalDefaults() -> RBTranslationSettings {
        lock.withLock { envelope.globalDefaults }
    }

    public func hasOverride(forGameId gameId: String?) -> Bool {
        guard let key = Self.canonicalGameKey(gameId) else { return false }
        return lock.withLock { envelope.perGame[key] != nil }
    }

    public func settings(forGameId gameId: String?) -> RBTranslationSettings {
        let key = Self.canonicalGameKey(gameId)
        return lock.withLock {
            if let key, let specific = envelope.perGame[key] {
                return specific
            }
            return envelope.globalDefaults
        }
    }

    public func saveGlobalDefaults(_ settings: RBTranslationSettings) {
        let clamped = settings.clamped()
        lock.withLock {
            envelope.globalDefaults = clamped
            envelope.hasCustomizedGlobalDefaults = true
            persistLocked()
        }
    }

    public func saveSettings(_ settings: RBTranslationSettings, forGameId gameId: String?) {
        let clamped = settings.clamped()
        guard let key = Self.canonicalGameKey(gameId) else {
            saveGlobalDefaults(clamped)
            return
        }
        lock.withLock {
            envelope.perGame[key] = clamped
            persistLocked()
        }
    }

    public func clearOverride(forGameId gameId: String?) {
        guard let key = Self.canonicalGameKey(gameId) else { return }
        lock.withLock {
            guard envelope.perGame.removeValue(forKey: key) != nil else { return }
            persistLocked()
        }
    }
}
