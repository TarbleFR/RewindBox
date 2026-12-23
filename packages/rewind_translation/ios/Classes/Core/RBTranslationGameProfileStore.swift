import Foundation

/// Isolated dialogue/UI presentation family used to select the right stability & eviction
/// tool policy without global thresholds colliding across games (e.g. opaque dark JRPG panels
/// like FF4 vs translucent pastel light panels with dark ink like Harvest Moon vs floating 3D UI).
public enum RBTranslationPanelKind: String, Codable, Sendable, Equatable, CaseIterable {
    case unknown
    case opaqueDarkPanel
    case translucentLightPanel
    case floatingOverlayUI
}

/// Pure, isolated tool-policy parameters for a single `RBTranslationPanelKind`.
/// Tuning one family (e.g. fast ghost eviction on dark RPG panels) cannot alter or regress
/// an unrelated family (e.g. dark-ink stability on translucent light dialogue panels).
public struct RBTranslationPanelPolicy: Sendable, Equatable {
    public let kind: RBTranslationPanelKind
    /// When true, dialogue stability and eviction anchor on dark-ink stroke changes (`minGrid`)
    /// instead of raw bright/pastel background luminance mean, preventing animated scenery behind
    /// translucent dialogue boxes from falsely wiping static translations.
    public let useDarkInkStability: Bool
    /// Phase A settle-window eviction mean-diff threshold (non-ink-anchored panels).
    public let phaseAEvictMeanDiff: Double
    /// Phase B immediate dialogue-replacement mean-diff threshold.
    public let phaseBReplaceMeanDiff: Double
    /// Phase B immediate dialogue-replacement changed-cell fraction threshold.
    public let phaseBReplaceChangedFraction: Double
    /// Post-OCR freshness check (`filterBlocksStillFresh`) mean-diff threshold.
    public let filterFreshMeanDiff: Double
    /// Post-OCR freshness check changed-cell fraction threshold.
    public let filterFreshChangedFraction: Double
    /// Maximum settle wait when preserving an active overlay during subtle background shimmer.
    public let preserveSettleMaxWait: TimeInterval
    /// Whether a background polarity shift alone triggers immediate Phase B wipe.
    public let allowBackgroundPolarityEvict: Bool
    /// Dark-ink mean delta threshold on `minGrid` required to treat a translucent light panel as changed.
    public let darkInkChangeMeanThreshold: Double
    /// Fraction of dark-ink cells that must change (together with `darkInkMinChangedCells`) to unlock.
    public let darkInkChangedCellRatioThreshold: Double
    /// Minimum changed dark-ink cells required before ratio-based unlock triggers.
    public let darkInkMinChangedCells: Int

    public static func policy(for kind: RBTranslationPanelKind) -> RBTranslationPanelPolicy {
        switch kind {
        case .opaqueDarkPanel:
            return RBTranslationPanelPolicy(
                kind: .opaqueDarkPanel,
                useDarkInkStability: false,
                phaseAEvictMeanDiff: 2.6,
                phaseBReplaceMeanDiff: 4.2,
                phaseBReplaceChangedFraction: 0.14,
                filterFreshMeanDiff: 6.5,
                filterFreshChangedFraction: 0.20,
                preserveSettleMaxWait: 0.90,
                allowBackgroundPolarityEvict: true,
                darkInkChangeMeanThreshold: 14.0,
                darkInkChangedCellRatioThreshold: 0.18,
                darkInkMinChangedCells: 3
            )
        case .translucentLightPanel:
            return RBTranslationPanelPolicy(
                kind: .translucentLightPanel,
                useDarkInkStability: true,
                phaseAEvictMeanDiff: 14.0,
                phaseBReplaceMeanDiff: 14.0,
                phaseBReplaceChangedFraction: 0.42,
                filterFreshMeanDiff: 14.0,
                filterFreshChangedFraction: 0.42,
                preserveSettleMaxWait: 1.60,
                allowBackgroundPolarityEvict: false,
                darkInkChangeMeanThreshold: 14.0,
                darkInkChangedCellRatioThreshold: 0.18,
                darkInkMinChangedCells: 3
            )
        case .floatingOverlayUI, .unknown:
            return RBTranslationPanelPolicy(
                kind: kind,
                useDarkInkStability: false,
                phaseAEvictMeanDiff: 2.6,
                phaseBReplaceMeanDiff: 7.5,
                phaseBReplaceChangedFraction: 0.22,
                filterFreshMeanDiff: 6.5,
                filterFreshChangedFraction: 0.20,
                preserveSettleMaxWait: 1.10,
                allowBackgroundPolarityEvict: true,
                darkInkChangeMeanThreshold: 14.0,
                darkInkChangedCellRatioThreshold: 0.18,
                darkInkMinChangedCells: 3
            )
        }
    }
}

/// Automatically learned technical presentation profile persisted per game in the background.
/// Stores strictly structural tool selection (dominant panel family votes) and confirmed proper-noun
/// vocabulary (e.g. character/place names) — NEVER stores gameplay dialogue sentences.
public struct RBTranslationGameProfile: Codable, Sendable, Equatable {
    public static let maxTitleCaseProperNouns = 32
    public static let maxProtectedAllCapsNames = 16

    public var dominantPanelKind: RBTranslationPanelKind
    public var panelKindVotes: [String: Int]
    public var confirmedProperNouns: [String]
    public var protectedAllCapsNames: [String]
    public var updatedAtEpoch: Int64

    public static let empty = RBTranslationGameProfile(
        dominantPanelKind: .unknown,
        panelKindVotes: [:],
        confirmedProperNouns: [],
        protectedAllCapsNames: [],
        updatedAtEpoch: 0
    )

    public init(
        dominantPanelKind: RBTranslationPanelKind = .unknown,
        panelKindVotes: [String: Int] = [:],
        confirmedProperNouns: [String] = [],
        protectedAllCapsNames: [String] = [],
        updatedAtEpoch: Int64 = 0
    ) {
        self.dominantPanelKind = dominantPanelKind
        self.panelKindVotes = panelKindVotes
        self.confirmedProperNouns = confirmedProperNouns
        self.protectedAllCapsNames = protectedAllCapsNames
        self.updatedAtEpoch = updatedAtEpoch
    }

    public var confirmedProperNounsSet: Set<String> {
        Set(confirmedProperNouns)
    }

    public var protectedAllCapsNamesSet: Set<String> {
        Set(protectedAllCapsNames)
    }
}

/// Thread-safe background store persisting per-game auto-learned presentation profiles and
/// confirmed proper-noun glossaries under `Documents/RewindTranslation/profiles.json`.
/// Never modifies user preferences (`settings.json`), ROMs, or game saves.
public final class RBTranslationGameProfileStore: @unchecked Sendable {
    public static let shared = RBTranslationGameProfileStore()
    public static let currentSchemaVersion = 1

    private struct StorageEnvelope: Codable {
        var schemaVersion: Int
        var pipelineVersion: String
        var profiles: [String: RBTranslationGameProfile]
    }

    private let lock = NSLock()
    private let fileURL: URL?
    private let maxProfiles: Int
    private var envelope: StorageEnvelope

    public init(
        fileURL: URL? = nil,
        maxProfiles: Int = 256,
        useDiskPersistence: Bool = true,
        pipelineVersion: String = RBTranslationCache.currentPipelineVersion
    ) {
        self.maxProfiles = max(16, maxProfiles)
        let trimmedVersion = pipelineVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedVersion = trimmedVersion.isEmpty ? RBTranslationCache.currentPipelineVersion : trimmedVersion
        if useDiskPersistence {
            let resolvedURL = fileURL ?? Self.defaultFileURL()
            self.fileURL = resolvedURL
            self.envelope = Self.loadFromDisk(url: resolvedURL, expectedPipelineVersion: resolvedVersion)
        } else {
            self.fileURL = nil
            self.envelope = StorageEnvelope(
                schemaVersion: Self.currentSchemaVersion,
                pipelineVersion: resolvedVersion,
                profiles: [:]
            )
        }
    }

    private static func defaultFileURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs
            .appendingPathComponent("RewindTranslation", isDirectory: true)
            .appendingPathComponent("profiles.json", isDirectory: false)
    }

    private static func loadFromDisk(url: URL, expectedPipelineVersion: String) -> StorageEnvelope {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(StorageEnvelope.self, from: data),
           decoded.schemaVersion == Self.currentSchemaVersion
        {
            return StorageEnvelope(
                schemaVersion: Self.currentSchemaVersion,
                pipelineVersion: expectedPipelineVersion,
                profiles: decoded.profiles
            )
        }
        return StorageEnvelope(
            schemaVersion: Self.currentSchemaVersion,
            pipelineVersion: expectedPipelineVersion,
            profiles: [:]
        )
    }

    private static func canonicalScope(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed != "global" else { return nil }
        return trimmed
    }

    private func persistLocked() {
        guard let fileURL else { return }
        pruneLockedIfNeeded()
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(envelope) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func pruneLockedIfNeeded() {
        guard envelope.profiles.count > maxProfiles else { return }
        let sortedKeys = envelope.profiles
            .sorted { $0.value.updatedAtEpoch < $1.value.updatedAtEpoch }
            .map(\.key)
        let excess = envelope.profiles.count - maxProfiles
        for key in sortedKeys.prefix(excess) {
            envelope.profiles.removeValue(forKey: key)
        }
    }

    public func profile(forGameScope scope: String) -> RBTranslationGameProfile {
        guard let key = Self.canonicalScope(scope) else { return .empty }
        return lock.withLock {
            envelope.profiles[key] ?? .empty
        }
    }

    /// Records an observed dialogue panel family for `scope` and automatically promotes the
    /// dominant presentation tool once consistent evidence accumulates (>= 2 votes and >= 50% share).
    @discardableResult
    public func recordObservedPanelKind(
        _ kind: RBTranslationPanelKind,
        forGameScope scope: String
    ) -> RBTranslationPanelKind {
        guard kind != .unknown, let key = Self.canonicalScope(scope) else {
            return .unknown
        }
        return lock.withLock {
            var current = envelope.profiles[key] ?? .empty
            let previousDominant = current.dominantPanelKind
            let currentVotes = current.panelKindVotes[kind.rawValue] ?? 0
            current.panelKindVotes[kind.rawValue] = min(currentVotes + 1, 500)

            var totalVotes = 0
            var topKind: RBTranslationPanelKind = .unknown
            var topVotes = 0
            for candidate in [RBTranslationPanelKind.opaqueDarkPanel, .translucentLightPanel, .floatingOverlayUI] {
                let v = current.panelKindVotes[candidate.rawValue] ?? 0
                totalVotes += v
                if v > topVotes {
                    topVotes = v
                    topKind = candidate
                }
            }
            if topVotes >= 2 && topVotes * 2 >= totalVotes {
                current.dominantPanelKind = topKind
            }
            current.updatedAtEpoch = Int64(Date().timeIntervalSince1970)
            envelope.profiles[key] = current

            if current.dominantPanelKind != previousDominant || totalVotes <= 4 || totalVotes % 8 == 0 {
                persistLocked()
            }
            return current.dominantPanelKind
        }
    }

    /// Persists confirmed single-word proper nouns learned from clean high-confidence OCR passes
    /// so subsequent sessions of the same game self-heal retro OCR glyph misreads on line 1.
    public func recordConfirmedProperNouns(
        titleCase: [String] = [],
        allCaps: [String] = [],
        forGameScope scope: String
    ) {
        guard let key = Self.canonicalScope(scope) else { return }
        guard !titleCase.isEmpty || !allCaps.isEmpty else { return }
        lock.withLock {
            var current = envelope.profiles[key] ?? .empty
            var changed = false

            for raw in titleCase {
                guard current.confirmedProperNouns.count < RBTranslationGameProfile.maxTitleCaseProperNouns else {
                    break
                }
                let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard word.count >= 3, word.count <= 20,
                      let first = word.first, first.isASCII, first.isUppercase,
                      word.allSatisfy({ $0.isASCII && $0.isLetter }),
                      word.dropFirst().contains(where: \.isLowercase)
                else {
                    continue
                }
                let conflicts = current.confirmedProperNouns.contains { existing in
                    existing.caseInsensitiveCompare(word) == .orderedSame
                        || RBTranslationGlossary.isSingleConfusableRetroGlyphDiff(existing, word)
                }
                if !conflicts {
                    current.confirmedProperNouns.append(word)
                    changed = true
                }
            }

            for raw in allCaps {
                guard current.protectedAllCapsNames.count < RBTranslationGameProfile.maxProtectedAllCapsNames else {
                    break
                }
                let word = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard word.count >= 2, word.count <= 10,
                      word.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase })
                else {
                    continue
                }
                if !current.protectedAllCapsNames.contains(word) {
                    current.protectedAllCapsNames.append(word)
                    changed = true
                }
            }

            guard changed else { return }
            current.updatedAtEpoch = Int64(Date().timeIntervalSince1970)
            envelope.profiles[key] = current
            persistLocked()
        }
    }

    public func clearProfile(forGameScope scope: String) {
        guard let key = Self.canonicalScope(scope) else { return }
        lock.withLock {
            guard envelope.profiles.removeValue(forKey: key) != nil else { return }
            persistLocked()
        }
    }

    public func clearAll() {
        lock.withLock {
            guard !envelope.profiles.isEmpty else { return }
            envelope.profiles.removeAll()
            persistLocked()
        }
    }
}
