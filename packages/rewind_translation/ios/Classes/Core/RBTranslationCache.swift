import CryptoKit
import Foundation
import SQLite3

private let rbSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Two-level on-device translation cache:
/// 1. Fast in-memory LRU map (bounded, O(1) lookup, trimmed under memory warning)
/// 2. Persistent SQLite database in `Library/Caches/RewindTranslation/cache.sqlite3`
///
/// Keyed by SHA-256 of `(pipelineVersion, sourceLanguage, targetLanguage, contextScope, normalizedText)`
/// so identical game dialogues, menus, and repeated UI labels translate in < 0.1 ms with zero wait,
/// while pipeline/glossary upgrades automatically purge stale entries from older app builds on open
/// without touching user preferences (`settings.json`).
public actor RBTranslationCache {
    public static let shared = RBTranslationCache()

    /// Bump whenever OCR post-processing, glossary mappings, or register harmonization changes so
    /// legacy SQLite entries produced by older IPAs never keep replaying fixed errors across upgrades.
    public static let currentPipelineVersion = "v2"

    public struct Stats: Sendable, Equatable {
        public let hits: Int
        public let misses: Int
        public let memoryCount: Int

        public var hitRatePercent: Double {
            let total = hits + misses
            guard total > 0 else { return 0.0 }
            return (Double(hits) / Double(total)) * 100.0
        }
    }

    private struct MemoryEntry {
        let value: String
        var lastAccessTick: UInt64
    }

    private final class SQLiteHandle: @unchecked Sendable {
        var pointer: OpaquePointer?
        deinit {
            if let pointer {
                sqlite3_close_v2(pointer)
            }
        }
    }

    private let maxMemoryEntries: Int
    private let maxDiskEntries: Int
    private let databaseURL: URL?
    public let pipelineVersion: String
    private var memory: [String: MemoryEntry] = [:]
    private var accessTick: UInt64 = 0
    private var hitCount: Int = 0
    private var missCount: Int = 0
    private var diskWritesSincePrune: Int = 0
    private let sqliteHandle = SQLiteHandle()
    private var databaseOpened: Bool = false
    private var didPurgeLegacyVersionOnOpen: Bool = false

    public init(
        databaseURL: URL? = nil,
        maxMemoryEntries: Int = 1024,
        maxDiskEntries: Int = 10_000,
        useDiskPersistence: Bool = true,
        pipelineVersion: String = RBTranslationCache.currentPipelineVersion
    ) {
        self.maxMemoryEntries = max(32, maxMemoryEntries)
        self.maxDiskEntries = max(128, maxDiskEntries)
        let trimmedVersion = pipelineVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        self.pipelineVersion = trimmedVersion.isEmpty ? Self.currentPipelineVersion : trimmedVersion
        if useDiskPersistence {
            self.databaseURL = databaseURL ?? Self.defaultDatabaseURL()
        } else {
            self.databaseURL = nil
        }
    }

    private static func defaultDatabaseURL() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches
            .appendingPathComponent("RewindTranslation", isDirectory: true)
            .appendingPathComponent("cache.sqlite3", isDirectory: false)
    }

    public static func makeKey(
        sourceLanguage: String,
        targetLanguage: String,
        text: String,
        contextScope: String = "",
        pipelineVersion: String = RBTranslationCache.currentPipelineVersion
    ) -> String {
        let normalizedVersion = pipelineVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let versionTag = normalizedVersion.isEmpty ? Self.currentPipelineVersion : normalizedVersion
        let normalizedSource = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
        let normalizedTarget = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        let normalizedText = normalizeTextForKey(text)
        let normalizedScope = contextScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let raw = normalizedScope.isEmpty
            ? "\(versionTag)\u{1F}\(normalizedSource)\u{1F}\(normalizedTarget)\u{1F}\(normalizedText)"
            : "\(versionTag)\u{1F}\(normalizedSource)\u{1F}\(normalizedTarget)\u{1F}\(normalizedScope)\u{1F}\(normalizedText)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func normalizeTextForKey(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var collapsed = ""
        collapsed.reserveCapacity(trimmed.count)
        var lastWasSpace = false
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    collapsed.append(" ")
                    lastWasSpace = true
                }
            } else {
                collapsed.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return collapsed
    }

    public func lookup(
        sourceLanguage: String,
        targetLanguage: String,
        text: String,
        contextScope: String = ""
    ) -> String? {
        let key = Self.makeKey(
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            text: text,
            contextScope: contextScope,
            pipelineVersion: pipelineVersion
        )
        if var entry = memory[key] {
            accessTick &+= 1
            entry.lastAccessTick = accessTick
            memory[key] = entry
            hitCount += 1
            return entry.value
        }

        if let diskValue = readFromSQLite(key: key) {
            storeInMemory(key: key, value: diskValue)
            hitCount += 1
            return diskValue
        }

        missCount += 1
        return nil
    }

    public func store(
        sourceLanguage: String,
        targetLanguage: String,
        sourceText: String,
        translatedText: String,
        contextScope: String = ""
    ) {
        let trimmedTranslated = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTranslated.isEmpty else { return }
        let key = Self.makeKey(
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            text: sourceText,
            contextScope: contextScope,
            pipelineVersion: pipelineVersion
        )
        storeInMemory(key: key, value: trimmedTranslated)
        writeToSQLite(key: key, value: trimmedTranslated)
    }

    /// Surgically evicts a single stale or poisoned entry from both memory and SQLite without
    /// purging valid user translations or settings.
    public func remove(
        sourceLanguage: String,
        targetLanguage: String,
        text: String,
        contextScope: String = ""
    ) {
        let key = Self.makeKey(
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            text: text,
            contextScope: contextScope,
            pipelineVersion: pipelineVersion
        )
        memory.removeValue(forKey: key)
        deleteFromSQLite(key: key)
    }

    public func stats() -> Stats {
        Stats(hits: hitCount, misses: missCount, memoryCount: memory.count)
    }

    public func resetCounters() {
        hitCount = 0
        missCount = 0
    }

    /// Ensures the SQLite database is opened (running automatic pipeline-version migration if needed)
    /// and reports whether stale entries from an older pipeline version were purged.
    public func purgedLegacyVersionOnOpen() -> Bool {
        ensureDatabaseOpen()
        return didPurgeLegacyVersionOnOpen
    }

    /// Drops half of the in-memory entries on memory warnings while keeping SQLite intact.
    public func trimMemory(keepFraction: Double = 0.25) {
        let clamped = min(max(keepFraction, 0.0), 1.0)
        if clamped == 0.0 {
            memory.removeAll(keepingCapacity: false)
            return
        }
        let targetCount = Int(Double(memory.count) * clamped)
        guard memory.count > targetCount else { return }
        let sorted = memory.sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
        let toRemove = memory.count - targetCount
        for item in sorted.prefix(toRemove) {
            memory.removeValue(forKey: item.key)
        }
    }

    public func clearAll() {
        memory.removeAll(keepingCapacity: false)
        hitCount = 0
        missCount = 0
        ensureDatabaseOpen()
        if let db = sqliteHandle.pointer {
            sqlite3_exec(db, "DELETE FROM translations;", nil, nil, nil)
        }
    }

    private func storeInMemory(key: String, value: String) {
        accessTick &+= 1
        memory[key] = MemoryEntry(value: value, lastAccessTick: accessTick)
        if memory.count > maxMemoryEntries {
            let overflow = memory.count - maxMemoryEntries + max(16, maxMemoryEntries / 10)
            let oldest = memory.sorted { $0.value.lastAccessTick < $1.value.lastAccessTick }
            for item in oldest.prefix(overflow) {
                memory.removeValue(forKey: item.key)
            }
        }
    }

    private func ensureDatabaseOpen() {
        guard !databaseOpened, let databaseURL else { return }
        databaseOpened = true
        let folder = databaseURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            return
        }
        let schema = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        CREATE TABLE IF NOT EXISTS translations (
            cache_key TEXT PRIMARY KEY NOT NULL,
            translated_text TEXT NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_translations_updated ON translations(updated_at);
        CREATE TABLE IF NOT EXISTS cache_meta (
            meta_key TEXT PRIMARY KEY NOT NULL,
            meta_value TEXT NOT NULL
        );
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
        let storedVersion = readMetaValue(from: handle, key: "pipeline_version")
        if storedVersion != pipelineVersion {
            let hadLegacyRows = countTranslations(in: handle) > 0
            sqlite3_exec(handle, "DELETE FROM translations;", nil, nil, nil)
            writeMetaValue(to: handle, key: "pipeline_version", value: pipelineVersion)
            didPurgeLegacyVersionOnOpen = hadLegacyRows || (storedVersion != nil)
        }
        sqliteHandle.pointer = handle
    }

    private func readMetaValue(from db: OpaquePointer, key: String) -> String? {
        var stmt: OpaquePointer?
        let sql = "SELECT meta_value FROM cache_meta WHERE meta_key = ?1 LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, rbSQLiteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func writeMetaValue(to db: OpaquePointer, key: String, value: String) {
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO cache_meta (meta_key, meta_value)
        VALUES (?1, ?2)
        ON CONFLICT(meta_key) DO UPDATE SET
            meta_value = excluded.meta_value;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, rbSQLiteTransient)
        sqlite3_bind_text(stmt, 2, value, -1, rbSQLiteTransient)
        sqlite3_step(stmt)
    }

    private func countTranslations(in db: OpaquePointer) -> Int {
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM translations;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return 0
        }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    private func readFromSQLite(key: String) -> String? {
        ensureDatabaseOpen()
        guard let db = sqliteHandle.pointer else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT translated_text FROM translations WHERE cache_key = ?1 LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, rbSQLiteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func writeToSQLite(key: String, value: String) {
        ensureDatabaseOpen()
        guard let db = sqliteHandle.pointer else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO translations (cache_key, translated_text, updated_at)
        VALUES (?1, ?2, ?3)
        ON CONFLICT(cache_key) DO UPDATE SET
            translated_text = excluded.translated_text,
            updated_at = excluded.updated_at;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return
        }
        let now = Int64(Date().timeIntervalSince1970)
        sqlite3_bind_text(stmt, 1, key, -1, rbSQLiteTransient)
        sqlite3_bind_text(stmt, 2, value, -1, rbSQLiteTransient)
        sqlite3_bind_int64(stmt, 3, now)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)

        diskWritesSincePrune += 1
        if diskWritesSincePrune >= 200 {
            diskWritesSincePrune = 0
            pruneSQLite()
        }
    }

    private func deleteFromSQLite(key: String) {
        ensureDatabaseOpen()
        guard let db = sqliteHandle.pointer else { return }
        var stmt: OpaquePointer?
        let sql = "DELETE FROM translations WHERE cache_key = ?1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, key, -1, rbSQLiteTransient)
        sqlite3_step(stmt)
    }

    private func pruneSQLite() {
        guard let db = sqliteHandle.pointer else { return }
        let sql = """
        DELETE FROM translations
        WHERE cache_key IN (
            SELECT cache_key FROM translations
            ORDER BY updated_at DESC
            LIMIT -1 OFFSET \(maxDiskEntries)
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }
}
