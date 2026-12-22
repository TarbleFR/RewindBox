import Foundation
import Metal
import os
import QuartzCore
import UIKit

/// Structured outcome emitted by `RBTranslationPipelineWorker` so the UI layer can update blocks
/// AND show discreet non-interactive feedback (e.g. missing offline model or empty manual scan).
public enum RBTranslationPipelineNotice: Sendable, Equatable {
    case none
    case noTextDetected
    case alreadyInTargetLanguage
    case modelNotInstalled(source: String, target: String)
}

/// Serialized off-main pipeline actor executing visual change detection, Vision OCR,
/// dialogue grouping, two-level caching, Apple Translation batching, and temporal stabilization.
///
/// Bounded queue policy: at most 1 frame is actively processed and at most 1 newer pending frame
/// is held; any superseded frame is dropped immediately so latency stays fresh and RAM stays flat.
public actor RBTranslationPipelineWorker {
    private struct LockedBlockEntry: Sendable {
        let block: RBTranslatedTextBlock
        let lockedSignature: RBTranslationChangeDetector.Signature
        let panelKind: RBTranslationPanelKind
    }

    private struct ConfirmedSentenceMemory: Sendable {
        let normalizedSource: String
        let translatedText: String
        let qualityScore: Double
    }

    private let visionEngine: RBTranslationVisionEngine
    private let translator: any RBTextTranslating
    private let cache: RBTranslationCache
    private let profileStore: RBTranslationGameProfileStore
    private let metrics: RBTranslationMetricsJournal
    private let gameId: String?
    private let gameTitle: String?
    private let gameScopeKey: String
    private let outsideRescanIntervalSeconds: TimeInterval
    private let maxMotionWaitSeconds: TimeInterval
    private let requiredSettleQuietSeconds: TimeInterval
    private var learnedPanelKind: RBTranslationPanelKind = .unknown

    private var changeDetector = RBTranslationChangeDetector()
    private var stabilizer = RBTranslationStabilizer()
    private var lastCommittedSignature: RBTranslationChangeDetector.Signature?
    private var lastOutsideScannedSignature: RBTranslationChangeDetector.Signature?
    private var lastActiveROIs: [CGRect] = []
    private var lockedEntries: [LockedBlockEntry] = []
    private var pendingHighlightPreservedEntries: [LockedBlockEntry] = []
    private var lastOutsideScanUptime: TimeInterval = 0
    private var lastFullOutsideScanUptime: TimeInterval = 0
    private var lastSettlingSignature: RBTranslationChangeDetector.Signature?
    private var recentSettlingSignatures: [RBTranslationChangeDetector.Signature] = []
    private var motionStartedUptime: TimeInterval?
    private var lastMotionObservedUptime: TimeInterval = 0
    private var sawMotionDuringSettle: Bool = false
    private var motionWatchROIs: [CGRect] = []
    private var pendingVacatedRetryROI: CGRect?
    private var vacatedRetryRemaining: Int = 0
    private var vacatedNeedsEnhancedRetry: Bool = false
    private var pendingOutsideChangeSinceLastScan: Bool = false
    private var staticRejectedRetryRemaining: Int = 0
    private var pendingStaticRetryROI: CGRect?
    private var staticRetryCountForCurrentScene: Int = 0
    private var isAwaitingSettle: Bool = false
    private var activeSettleMaxWaitSeconds: TimeInterval = 3.60
    private var activeSettleQuietSeconds: TimeInterval = 0.38
    private var lastPassWasProvisional: Bool = false
    private var hasVisibleOverlayBlocks: Bool = false
    private static let nonLatinGameCodes: Set<String> = [
        "ja", "zh-Hans", "zh-Hant", "ko", "ru", "ar", "uk", "th", "hi", "he",
    ]

    private var confirmedSessionSourceLanguage: String?
    private var confirmedSessionLanguageStreak: Int = 0
    private var lastDetectedSourceLanguage: String?
    private var lastScriptSwitchProbeUptime: TimeInterval = 0
    private var sessionProtectedProperNames: Set<String> = []
    private var sessionTitleCaseProperNouns: Set<String> = []
    private var recentConfirmedSentences: [ConfirmedSentenceMemory] = []
    private var pendingFrame: RBTranslationCapturedFrame?
    private var isProcessing: Bool = false
    private var currentSettings: RBTranslationSettings
    private var installedSourceLanguages: Set<String> = []
    private var installedLanguagesTarget: String?
    private var resultHandler: (@Sendable ([RBTranslatedTextBlock], RBTranslationSettings, RBTranslationPipelineNotice, Bool) -> Void)?
    private var cadenceHintHandler: (@Sendable (Bool, Int) -> Void)?
    private var detectedLanguageHandler: (@Sendable (String?) -> Void)?
    private var consecutiveUnchangedPasses: Int = 0
    private var consecutiveEmptyGameplayPasses: Int = 0
    private var consecutiveEmptyOutsideScans: Int = 0

    public init(
        settings: RBTranslationSettings,
        visionEngine: RBTranslationVisionEngine = RBTranslationVisionEngine(),
        translator: any RBTextTranslating,
        cache: RBTranslationCache = .shared,
        profileStore: RBTranslationGameProfileStore = .shared,
        metrics: RBTranslationMetricsJournal,
        outsideRescanIntervalSeconds: TimeInterval = 0.75,
        maxMotionWaitSeconds: TimeInterval = 3.60,
        requiredSettleQuietSeconds: TimeInterval? = nil,
        gameId: String? = nil,
        gameTitle: String? = nil
    ) {
        self.currentSettings = settings
        self.visionEngine = visionEngine
        self.translator = translator
        self.cache = cache
        self.profileStore = profileStore
        self.metrics = metrics
        self.gameId = gameId
        self.gameTitle = gameTitle
        let scopeKey = RBTranslationGlossary.gameScopeKey(gameId: gameId, gameTitle: gameTitle)
        self.gameScopeKey = scopeKey
        let persistedProfile = profileStore.profile(forGameScope: scopeKey)
        self.learnedPanelKind = persistedProfile.dominantPanelKind
        self.sessionTitleCaseProperNouns = persistedProfile.confirmedProperNounsSet
        self.sessionProtectedProperNames = persistedProfile.protectedAllCapsNamesSet
        self.outsideRescanIntervalSeconds = max(0.0, outsideRescanIntervalSeconds)
        let clampedMotion = max(0.0, maxMotionWaitSeconds)
        self.maxMotionWaitSeconds = clampedMotion
        let quietSeconds = max(
            0.0,
            requiredSettleQuietSeconds ?? (clampedMotion >= 1.5 ? 0.38 : 0.12)
        )
        self.requiredSettleQuietSeconds = quietSeconds
        self.activeSettleMaxWaitSeconds = clampedMotion
        self.activeSettleQuietSeconds = quietSeconds
    }

    private func resolvePanelKind(
        in signature: RBTranslationChangeDetector.Signature,
        normalizedBox: CGRect
    ) -> RBTranslationPanelKind {
        let live = RBTranslationChangeDetector.classifyPanelKind(in: signature, normalizedBox: normalizedBox)
        return live == .unknown ? learnedPanelKind : live
    }

    public func clearLearnedSessionMemory() {
        sessionProtectedProperNames.removeAll()
        sessionTitleCaseProperNouns.removeAll()
        recentConfirmedSentences.removeAll()
        learnedPanelKind = .unknown
    }

    public func setResultHandler(
        _ handler: (@Sendable ([RBTranslatedTextBlock], RBTranslationSettings, RBTranslationPipelineNotice, Bool) -> Void)?
    ) {
        resultHandler = handler
    }

    public func setCadenceHintHandler(
        _ handler: (@Sendable (Bool, Int) -> Void)?
    ) {
        cadenceHintHandler = handler
    }

    public func setDetectedLanguageHandler(
        _ handler: (@Sendable (String?) -> Void)?
    ) {
        detectedLanguageHandler = handler
    }

    public func detectedSourceLanguage() -> String? {
        lastDetectedSourceLanguage
    }

    public func updateInstalledSourceLanguages(_ installed: Set<String>, forTarget targetLanguage: String) {
        installedSourceLanguages = installed
        installedLanguagesTarget = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
    }

    public func updateSettings(_ settings: RBTranslationSettings) {
        let sourceLanguageChanged = currentSettings.sourceLanguage != settings.sourceLanguage
        let languageChanged = sourceLanguageChanged
            || currentSettings.targetLanguage != settings.targetLanguage
            || currentSettings.enabled != settings.enabled
        currentSettings = settings
        if languageChanged {
            installedLanguagesTarget = nil
            confirmedSessionSourceLanguage = nil
            confirmedSessionLanguageStreak = 0
            lastDetectedSourceLanguage = nil
            lastScriptSwitchProbeUptime = 0
            if sourceLanguageChanged {
                sessionProtectedProperNames.removeAll()
                sessionTitleCaseProperNouns.removeAll()
            } else {
                let persistedProfile = profileStore.profile(forGameScope: gameScopeKey)
                learnedPanelKind = persistedProfile.dominantPanelKind
                sessionTitleCaseProperNouns.formUnion(persistedProfile.confirmedProperNounsSet)
                sessionProtectedProperNames.formUnion(persistedProfile.protectedAllCapsNamesSet)
            }
            recentConfirmedSentences.removeAll()
            detectedLanguageHandler?(nil)
            changeDetector.reset()
            stabilizer.reset()
            lastCommittedSignature = nil
            lastOutsideScannedSignature = nil
            lastActiveROIs = []
            lockedEntries = []
            pendingHighlightPreservedEntries = []
            lastOutsideScanUptime = 0
            lastFullOutsideScanUptime = 0
            lastSettlingSignature = nil
            recentSettlingSignatures.removeAll(keepingCapacity: false)
            motionStartedUptime = nil
            lastMotionObservedUptime = 0
            sawMotionDuringSettle = false
            motionWatchROIs = []
            pendingVacatedRetryROI = nil
            vacatedRetryRemaining = 0
            vacatedNeedsEnhancedRetry = false
            pendingOutsideChangeSinceLastScan = false
            staticRejectedRetryRemaining = 0
            pendingStaticRetryROI = nil
            staticRetryCountForCurrentScene = 0
            isAwaitingSettle = false
            activeSettleMaxWaitSeconds = maxMotionWaitSeconds
            activeSettleQuietSeconds = requiredSettleQuietSeconds
            lastPassWasProvisional = false
            hasVisibleOverlayBlocks = false
            consecutiveUnchangedPasses = 0
            consecutiveEmptyGameplayPasses = 0
            consecutiveEmptyOutsideScans = 0
        }
    }

    public func resetVisualState() {
        changeDetector.reset()
        stabilizer.reset()
        lastCommittedSignature = nil
        lastOutsideScannedSignature = nil
        lastActiveROIs = []
        lockedEntries = []
        pendingHighlightPreservedEntries = []
        lastOutsideScanUptime = 0
        lastFullOutsideScanUptime = 0
        lastSettlingSignature = nil
        recentSettlingSignatures.removeAll(keepingCapacity: false)
        motionStartedUptime = nil
        lastMotionObservedUptime = 0
        sawMotionDuringSettle = false
        motionWatchROIs = []
        pendingVacatedRetryROI = nil
        vacatedRetryRemaining = 0
        vacatedNeedsEnhancedRetry = false
        pendingOutsideChangeSinceLastScan = false
        staticRejectedRetryRemaining = 0
        pendingStaticRetryROI = nil
        staticRetryCountForCurrentScene = 0
        isAwaitingSettle = false
        activeSettleMaxWaitSeconds = maxMotionWaitSeconds
        activeSettleQuietSeconds = requiredSettleQuietSeconds
        lastPassWasProvisional = false
        hasVisibleOverlayBlocks = false
        pendingFrame = nil
        consecutiveUnchangedPasses = 0
        consecutiveEmptyGameplayPasses = 0
        consecutiveEmptyOutsideScans = 0
    }

    public func unchangedStreak() -> Int {
        consecutiveUnchangedPasses
    }

    public func emptyGameplayStreak() -> Int {
        consecutiveEmptyGameplayPasses
    }

    /// Enqueues the latest captured frame. Drops any older unstarted pending frame immediately.
    public func submit(_ frame: RBTranslationCapturedFrame) {
        guard currentSettings.enabled else { return }
        if isProcessing {
            if pendingFrame != nil {
                metrics.recordFrameDroppedQueue()
            }
            // Preserve a forced manual trigger if a subsequent passive frame arrives before it runs.
            if let existing = pendingFrame, existing.forceRefresh, !frame.forceRefresh {
                return
            }
            pendingFrame = frame
            return
        }
        isProcessing = true
        Task.detached(priority: .utility) { [weak self] in
            await self?.drainLoop(startingWith: frame)
        }
    }

    /// Directly executes a single synchronous pipeline pass (also used by XCTests).
    public func processSingleFrame(_ frame: RBTranslationCapturedFrame) async -> [RBTranslatedTextBlock]? {
        let outcome = await processSingleFrameDetailed(frame)
        return outcome?.blocks
    }

    private func processSingleFrameDetailed(
        _ frame: RBTranslationCapturedFrame
    ) async -> (blocks: [RBTranslatedTextBlock], notice: RBTranslationPipelineNotice)? {
        let settings = currentSettings
        guard settings.enabled else { return nil }

        let nowUptime = frame.capturedAtUptime
        let signature: RBTranslationChangeDetector.Signature?
        switch frame.payload {
        case let .pixelBuffer(pb):
            signature = changeDetector.signature(from: pb, verticallyFlipped: frame.verticallyFlipped)
        case let .cgImage(img):
            signature = changeDetector.signature(from: img, verticallyFlipped: frame.verticallyFlipped)
        }

        var clearImmediatelyOnEmpty = frame.forceRefresh
        var stillLockedEntries: [LockedBlockEntry] = []
        var justSettled = false
        var capturedWhileStillMoving = false
        var wasMajorSceneCut = false
        var localizedDirtyROI: CGRect?
        var forceEnhancedLocalizedROI = false
        let previousCommittedSignature = lastCommittedSignature

        if frame.forceRefresh {
            lockedEntries = []
            pendingHighlightPreservedEntries = []
            lastOutsideScannedSignature = nil
            motionStartedUptime = nil
            lastMotionObservedUptime = 0
            sawMotionDuringSettle = false
            motionWatchROIs = []
            lastSettlingSignature = nil
            recentSettlingSignatures.removeAll(keepingCapacity: false)
            pendingVacatedRetryROI = nil
            vacatedRetryRemaining = 0
            vacatedNeedsEnhancedRetry = false
            pendingOutsideChangeSinceLastScan = false
            staticRejectedRetryRemaining = 0
            pendingStaticRetryROI = nil
            staticRetryCountForCurrentScene = 0
            isAwaitingSettle = false
            activeSettleMaxWaitSeconds = maxMotionWaitSeconds
            activeSettleQuietSeconds = requiredSettleQuietSeconds
            lastPassWasProvisional = false
            consecutiveEmptyGameplayPasses = 0
            consecutiveEmptyOutsideScans = 0
        }

        if let signature {
            let eval = changeDetector.evaluateDetailedAndCommit(
                signature: signature,
                activeNormalizedROIs: lastActiveROIs,
                force: frame.forceRefresh
            )
            lastCommittedSignature = signature
            wasMajorSceneCut = eval.majorSceneCut

            let shouldClearLowContrastFade = !frame.forceRefresh
                && signature.isLowContrastTransition
                && (hasVisibleOverlayBlocks || !lockedEntries.isEmpty || isAwaitingSettle)
            if eval.isUniformDark || shouldClearLowContrastFade {
                lockedEntries = []
                pendingHighlightPreservedEntries = []
                lastOutsideScannedSignature = nil
                lastActiveROIs = []
                motionStartedUptime = nil
                lastMotionObservedUptime = 0
                sawMotionDuringSettle = false
                motionWatchROIs = []
                lastSettlingSignature = nil
                recentSettlingSignatures.removeAll(keepingCapacity: false)
                pendingVacatedRetryROI = nil
                vacatedRetryRemaining = 0
                vacatedNeedsEnhancedRetry = false
                pendingOutsideChangeSinceLastScan = false
                staticRejectedRetryRemaining = 0
                pendingStaticRetryROI = nil
                staticRetryCountForCurrentScene = 0
                isAwaitingSettle = false
                lastPassWasProvisional = false
                consecutiveUnchangedPasses = 0
                consecutiveEmptyGameplayPasses = 0
                consecutiveEmptyOutsideScans = 0
                cadenceHintHandler?(false, 0)
                let cleared = stabilizer.update(with: [], clearImmediatelyOnEmpty: true, forceReplace: true)
                hasVisibleOverlayBlocks = false
                return (cleared, frame.forceRefresh ? .noTextDetected : .none)
            }

            if !frame.forceRefresh {
                // Phase A: Lightweight luma settle probing during active dialogue scrolling / typewriter animation.
                // Waits until text pixels truly finish printing (ignoring isolated blinking `▼` advance arrows
                // and dynamically watching lines growing below the box), requiring a brief quiet confirmation
                // window once typing motion was observed so OCR + translation run ONCE on the complete text.
                if isAwaitingSettle {
                    let prevSettle = lastSettlingSignature
                    if let prevSettle {
                        recentSettlingSignatures.append(prevSettle)
                        if recentSettlingSignatures.count > 3 {
                            recentSettlingSignatures.removeFirst(recentSettlingSignatures.count - 3)
                        }
                    }
                    lastSettlingSignature = signature
                    let rawStillMoving: Bool
                    if let prevSettle {
                        if !motionWatchROIs.isEmpty {
                            rawStillMoving = motionWatchROIs.contains { roi in
                                RBTranslationChangeDetector.hasROIChanged(
                                    previous: prevSettle,
                                    current: signature,
                                    normalizedBox: roi,
                                    ignoreBottomIndicatorBlink: true
                                )
                            }
                        } else {
                            rawStillMoving = RBTranslationChangeDetector.meanAbsoluteDiff(
                                previous: prevSettle,
                                current: signature
                            ) >= 3.0
                        }
                    } else {
                        rawStillMoving = false
                    }

                    // Periodic toggle across a 2-4 frame cycle (e.g. bobbing character portrait,
                    // translucent grass, or blinking cursor) is cyclic animation, not newly typing
                    // characters: settle immediately instead of stalling up to maxWait!
                    let stillMoving: Bool
                    if rawStillMoving, !recentSettlingSignatures.isEmpty {
                        let revertedToPrior = recentSettlingSignatures.contains { prior in
                            if !motionWatchROIs.isEmpty {
                                return !motionWatchROIs.contains { roi in
                                    RBTranslationChangeDetector.hasROIChanged(
                                        previous: prior,
                                        current: signature,
                                        normalizedBox: roi,
                                        ignoreBottomIndicatorBlink: true
                                    )
                                }
                            } else {
                                return RBTranslationChangeDetector.meanAbsoluteDiff(
                                    previous: prior,
                                    current: signature
                                ) < 3.0
                            }
                        }
                        stillMoving = !revertedToPrior
                    } else {
                        stillMoving = rawStillMoving
                    }

                    let elapsedMotion = motionStartedUptime.map { max(0.0, nowUptime - $0) } ?? activeSettleMaxWaitSeconds
                    // If an existing locked dialogue box changed internally while waiting on a sibling watch region,
                    // drop only that obsolete locked dialogue AND notify the overlay immediately so it never lingers.
                    var phaseAEvictedBlocks: [RBTranslatedTextBlock]?
                    if pendingHighlightPreservedEntries.isEmpty, !lockedEntries.isEmpty {
                        var evictedLocked = false
                        var remainingLocked: [LockedBlockEntry] = []
                        remainingLocked.reserveCapacity(lockedEntries.count)
                        for entry in lockedEntries {
                            let policy = RBTranslationPanelPolicy.policy(for: entry.panelKind)
                            let shouldEvict: Bool
                            if policy.useDarkInkStability {
                                let luma = RBTranslationChangeDetector.roiLumaRange(
                                    in: signature,
                                    normalizedBox: entry.block.sourceNormalizedBox
                                )
                                let lostContrast = (Int(luma.maxPeak) - Int(luma.minLuma)) < 55
                                shouldEvict = lostContrast || RBTranslationChangeDetector.hasDarkInkChanged(
                                    previous: entry.lockedSignature,
                                    current: signature,
                                    normalizedBox: entry.block.sourceNormalizedBox,
                                    policy: policy
                                )
                            } else {
                                let rc = RBTranslationChangeDetector.measureROIChange(
                                    previous: entry.lockedSignature,
                                    current: signature,
                                    normalizedBox: entry.block.sourceNormalizedBox
                                )
                                shouldEvict = !rc.isIsolatedBottomIndicatorBlink && rc.meanDiff >= policy.phaseAEvictMeanDiff
                            }
                            if shouldEvict {
                                evictedLocked = true
                            } else {
                                remainingLocked.append(entry)
                            }
                        }
                        if evictedLocked {
                            lockedEntries = remainingLocked
                            let updatedVisible = stabilizer.update(
                                with: remainingLocked.map(\.block),
                                clearImmediatelyOnEmpty: true,
                                forceReplace: true
                            )
                            hasVisibleOverlayBlocks = !updatedVisible.isEmpty
                            phaseAEvictedBlocks = updatedVisible
                        }
                    }
                    if stillMoving {
                        sawMotionDuringSettle = true
                        lastMotionObservedUptime = nowUptime
                        if elapsedMotion < activeSettleMaxWaitSeconds {
                            metrics.recordFrameSkippedUnchanged()
                            cadenceHintHandler?(true, 0)
                            if let evicted = phaseAEvictedBlocks {
                                return (evicted, .none)
                            }
                            return nil
                        }
                    } else if sawMotionDuringSettle
                        && (nowUptime - lastMotionObservedUptime) < activeSettleQuietSeconds
                        && elapsedMotion < activeSettleMaxWaitSeconds
                    {
                        // Confirm text truly stopped typing (avoiding firing on a brief comma/line-wrap pause).
                        metrics.recordFrameSkippedUnchanged()
                        cadenceHintHandler?(true, 0)
                        if let evicted = phaseAEvictedBlocks {
                            return (evicted, .none)
                        }
                        return nil
                    } else if !sawMotionDuringSettle
                        && elapsedMotion < 0.20
                        && elapsedMotion < activeSettleMaxWaitSeconds
                    {
                        // Grant a fast 2nd probe (~240ms total) before translating a brand-new box so
                        // frame-1 typewriter leads like "Please" are never translated before line 2 prints.
                        metrics.recordFrameSkippedUnchanged()
                        cadenceHintHandler?(true, 0)
                        if let evicted = phaseAEvictedBlocks {
                            return (evicted, .none)
                        }
                        return nil
                    }

                    capturedWhileStillMoving = stillMoving
                    isAwaitingSettle = false
                    activeSettleMaxWaitSeconds = maxMotionWaitSeconds
                    activeSettleQuietSeconds = requiredSettleQuietSeconds
                    sawMotionDuringSettle = false
                    motionStartedUptime = nil
                    lastMotionObservedUptime = 0
                    motionWatchROIs = []
                    lastSettlingSignature = nil
                    recentSettlingSignatures.removeAll(keepingCapacity: false)
                    clearImmediatelyOnEmpty = true
                    justSettled = true
                } else if !eval.changed {
                    let hasPendingVacatedRetry = pendingVacatedRetryROI != nil && vacatedRetryRemaining > 0
                    let duePendingOutsideRescan = pendingOutsideChangeSinceLastScan
                        && (nowUptime - lastOutsideScanUptime) >= outsideRescanIntervalSeconds
                    let dueStaticRejectedRetry = staticRejectedRetryRemaining > 0
                        && (nowUptime - lastOutsideScanUptime) >= outsideRescanIntervalSeconds
                    if lastPassWasProvisional {
                        clearImmediatelyOnEmpty = true
                    } else if hasPendingVacatedRetry, let retryROI = pendingVacatedRetryROI {
                        // Bounded targeted localized enhanced retry on an unrecognized vacated text zone
                        // (e.g. difficulty menu appearing after title options vanished) — never full-screen!
                        vacatedRetryRemaining -= 1
                        vacatedNeedsEnhancedRetry = false
                        if vacatedRetryRemaining <= 0 {
                            pendingVacatedRetryROI = nil
                        }
                        localizedDirtyROI = retryROI
                        forceEnhancedLocalizedROI = true
                        metrics.recordRegionDiagnostics(uncertainRetry: 1)
                    } else if duePendingOutsideRescan {
                        // A staggered menu/popup finished landing during the previous outside-scan cooldown
                        // (e.g. Smash Bros `Training Mode` / `Bonus 1 Practice` / `Bonus2 Practice` arriving
                        // right after `1P Game` locked). Now that cooldown elapsed, rescan cleanly!
                        pendingOutsideChangeSinceLastScan = false
                    } else if dueStaticRejectedRetry {
                        // One bounded recovery pass when a newly displayed static screen had text rejected
                        // or hit a transient translation error on its first read.
                        staticRejectedRetryRemaining -= 1
                        if let retryROI = pendingStaticRetryROI {
                            localizedDirtyROI = retryROI
                            forceEnhancedLocalizedROI = true
                            pendingStaticRetryROI = nil
                        }
                        metrics.recordRegionDiagnostics(uncertainRetry: 1)
                    } else {
                        consecutiveUnchangedPasses = min(consecutiveUnchangedPasses + 1, 20)
                        metrics.recordFrameSkippedUnchanged()
                        cadenceHintHandler?(false, consecutiveUnchangedPasses)
                        return nil
                    }
                } else {
                    staticRetryCountForCurrentScene = 0
                    staticRejectedRetryRemaining = 0
                    pendingStaticRetryROI = nil
                }

                // Phase B: Per-block ROI pixel locks in source-buffer coordinates with blinking-cursor immunity
                // and immediate removal of genuinely changed/obsolete bubbles.
                if eval.majorSceneCut {
                    let hadExistingOverlay = !lockedEntries.isEmpty
                    lockedEntries = []
                    pendingHighlightPreservedEntries = []
                    lastOutsideScannedSignature = nil
                    pendingVacatedRetryROI = nil
                    vacatedRetryRemaining = 0
                    vacatedNeedsEnhancedRetry = false
                    pendingOutsideChangeSinceLastScan = false
                    staticRejectedRetryRemaining = 0
                    pendingStaticRetryROI = nil
                    staticRetryCountForCurrentScene = 0
                    consecutiveEmptyGameplayPasses = 0
                    consecutiveEmptyOutsideScans = 0
                    clearImmediatelyOnEmpty = true

                    // A brand-new dark dialogue window opening over bright sky/scenery (e.g. a 25%-area
                    // black dialogue box opening over blue sky + moving clouds) exceeds `sceneCutThreshold`
                    // (18.0)! Probe 1 fast settle tick on the newly opened localized high-contrast text
                    // region so typewriter text finishes printing before OCR + translation run ONCE
                    // (while immediately clearing any stale previous overlay if one existed).
                    if maxMotionWaitSeconds > 0,
                       !justSettled,
                       !lastPassWasProvisional,
                       let prevSig = previousCommittedSignature,
                       let textBoxRegion = RBTranslationChangeDetector.changedHighContrastTextRegion(
                           previous: prevSig,
                           current: signature
                       )
                    {
                        let panelWatch = RBTranslationChangeDetector.expandDarkDialoguePanelBounds(
                            in: signature,
                            from: textBoxRegion,
                            maxExtraHeight: 0.22
                        )
                        isAwaitingSettle = true
                        activeSettleMaxWaitSeconds = maxMotionWaitSeconds
                        activeSettleQuietSeconds = requiredSettleQuietSeconds
                        sawMotionDuringSettle = false
                        motionStartedUptime = nowUptime
                        lastMotionObservedUptime = nowUptime
                        motionWatchROIs = [panelWatch]
                        lastSettlingSignature = signature
                        recentSettlingSignatures.removeAll(keepingCapacity: false)
                        consecutiveUnchangedPasses = 0
                        cadenceHintHandler?(true, 0)
                        if hadExistingOverlay || hasVisibleOverlayBlocks {
                            let cleared = stabilizer.update(with: [], clearImmediatelyOnEmpty: true, forceReplace: true)
                            hasVisibleOverlayBlocks = false
                            return (cleared, .none)
                        }
                        metrics.recordFrameSkippedUnchanged()
                        return nil
                    }
                    if hadExistingOverlay && !frame.forceRefresh {
                        let cleared = stabilizer.update(with: [], clearImmediatelyOnEmpty: true, forceReplace: true)
                        hasVisibleOverlayBlocks = false
                        resultHandler?(cleared, settings, .none, false)
                    }
                } else if !lockedEntries.isEmpty {
                    var locked: [LockedBlockEntry] = []
                    var unlocked: [(entry: LockedBlockEntry, change: RBTranslationChangeDetector.ROIChange)] = []
                    for entry in lockedEntries {
                        if RBTranslationChangeDetector.hasMajorSceneShift(
                            previous: entry.lockedSignature,
                            current: signature
                        ) {
                            let globalDiff = RBTranslationChangeDetector.meanAbsoluteDiff(
                                previous: entry.lockedSignature,
                                current: signature
                            )
                            let synthChange = RBTranslationChangeDetector.ROIChange(
                                meanDiff: max(globalDiff, 26.0),
                                maxCellDiff: 255,
                                changedCells: 16,
                                sampleCount: 16
                            )
                            unlocked.append((entry, synthChange))
                            continue
                        }
                        let roiLuma = RBTranslationChangeDetector.roiLumaRange(
                            in: signature,
                            normalizedBox: entry.block.sourceNormalizedBox
                        )
                        if (Int(roiLuma.maxPeak) - Int(roiLuma.minLuma)) < 55 {
                            let synthChange = RBTranslationChangeDetector.ROIChange(
                                meanDiff: 18.0,
                                maxCellDiff: 180,
                                changedCells: 12,
                                sampleCount: 12
                            )
                            unlocked.append((entry, synthChange))
                            continue
                        }
                        let policy = RBTranslationPanelPolicy.policy(for: entry.panelKind)
                        let roiChange = RBTranslationChangeDetector.measureROIChange(
                            previous: entry.lockedSignature,
                            current: signature,
                            normalizedBox: entry.block.sourceNormalizedBox
                        )
                        // Ignore isolated bottom-center blinking prompt arrows (`▼`) on large dialogue boxes
                        // so static dialogues (e.g. Tanzra) NEVER unlock and churn translations!
                        if !policy.useDarkInkStability && roiChange.isIsolatedBottomIndicatorBlink {
                            locked.append(entry)
                            continue
                        }
                        let changed: Bool
                        if policy.useDarkInkStability {
                            changed = RBTranslationChangeDetector.hasDarkInkChanged(
                                previous: entry.lockedSignature,
                                current: signature,
                                normalizedBox: entry.block.sourceNormalizedBox,
                                policy: policy
                            )
                        } else if roiChange.sampleCount <= 0 {
                            changed = false
                        } else if roiChange.sampleCount >= 12 {
                            // Large multi-line dialogue box: detect page advances promptly while still ignoring blinking arrows.
                            let minCells = max(3, roiChange.sampleCount / 14)
                            changed = roiChange.meanDiff >= 2.4 || roiChange.changedCells >= minCells
                        } else if roiChange.sampleCount <= 4 {
                            changed = roiChange.meanDiff >= 2.6 || roiChange.maxCellDiff >= 14
                        } else {
                            changed = roiChange.meanDiff >= 2.6 || roiChange.changedCells >= 2
                        }
                        if changed {
                            unlocked.append((entry, roiChange))
                        } else {
                            locked.append(entry)
                        }
                    }
                    stillLockedEntries = locked
                    if !locked.isEmpty {
                        metrics.recordRegionDiagnostics(locked: locked.count)
                    }

                    if unlocked.isEmpty {
                        let outsideBackoffMultiplier: Double
                        switch consecutiveEmptyOutsideScans {
                        case 0: outsideBackoffMultiplier = 1.0
                        case 1: outsideBackoffMultiplier = 1.5
                        case 2: outsideBackoffMultiplier = 2.5
                        default: outsideBackoffMultiplier = 4.0
                        }
                        let onlyCompactLabelLocked = !stillLockedEntries.isEmpty
                            && stillLockedEntries.allSatisfy {
                                $0.block.lineCount == 1 && $0.block.sourceNormalizedBox.width <= 0.30
                            }
                        let hasHighContrastDirtyOutside: Bool = {
                            guard onlyCompactLabelLocked,
                                  let prevOutsideSig = lastOutsideScannedSignature ?? previousCommittedSignature,
                                  let dirty = RBTranslationChangeDetector.changedBoundingBox(
                                      previous: prevOutsideSig,
                                      current: signature
                                  )
                            else {
                                return false
                            }
                            let luma = RBTranslationChangeDetector.roiLumaRange(in: signature, normalizedBox: dirty)
                            return (Int(luma.maxPeak) - Int(luma.minLuma)) >= 120
                        }()
                        let effectiveOutsideInterval = hasHighContrastDirtyOutside
                            ? outsideRescanIntervalSeconds
                            : (outsideRescanIntervalSeconds * outsideBackoffMultiplier)

                        // If new lines/characters just started typing directly BELOW or to the RIGHT of an
                        // already-locked dialogue fragment (both dark-on-light and light-on-dark panels),
                        // probe the growth strip and enter settle debounce before translating!
                        if maxMotionWaitSeconds > 0,
                           !justSettled,
                           localizedDirtyROI == nil,
                           eval.changed,
                           let prevSig = previousCommittedSignature
                        {
                            var growingWatch: CGRect?
                            let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
                            for entry in stillLockedEntries {
                                let lb = entry.block.sourceNormalizedBox
                                let panelBounded = RBTranslationChangeDetector.expandDarkDialoguePanelBounds(
                                    in: signature,
                                    from: lb,
                                    maxExtraHeight: 0.14
                                )
                                var detectedWatch: CGRect?
                                let belowMinY = max(0.0, lb.maxY - 0.01)
                                let belowMaxY = min(1.0, max(panelBounded.maxY, lb.maxY + 0.035), lb.maxY + 0.14)
                                let belowHeight = belowMaxY - belowMinY
                                if belowHeight >= 0.03 {
                                    let belowStrip = CGRect(
                                        x: lb.minX,
                                        y: belowMinY,
                                        width: max(lb.width, panelBounded.maxX - lb.minX),
                                        height: belowHeight
                                    ).intersection(unit)
                                    if !belowStrip.isNull {
                                        let rcBelow = RBTranslationChangeDetector.measureROIChange(
                                            previous: prevSig,
                                            current: signature,
                                            normalizedBox: belowStrip
                                        )
                                        if !rcBelow.isIsolatedBottomIndicatorBlink && rcBelow.changedCells >= 4 {
                                            let unionCheck = lb.union(belowStrip).intersection(unit)
                                            let rc = RBTranslationChangeDetector.measureROIChange(
                                                previous: prevSig,
                                                current: signature,
                                                normalizedBox: unionCheck
                                            )
                                            let luma = RBTranslationChangeDetector.roiLumaRange(
                                                in: signature,
                                                normalizedBox: belowStrip
                                            )
                                            if !rc.isIsolatedBottomIndicatorBlink,
                                               luma.minLuma <= 72,
                                               (Int(luma.maxPeak) - Int(luma.minLuma)) >= 115
                                            {
                                                detectedWatch = unionCheck
                                            }
                                        }
                                    }
                                }
                                if detectedWatch == nil && lb.width < 0.72 && lb.maxX < 0.90 {
                                    let rightX = min(1.0, lb.maxX)
                                    let rightW = min(1.0 - rightX, 0.35)
                                    if rightW >= 0.03 {
                                        let rightStrip = CGRect(
                                            x: rightX,
                                            y: lb.minY,
                                            width: rightW,
                                            height: lb.height
                                        ).intersection(unit)
                                        if !rightStrip.isNull {
                                            let rcRight = RBTranslationChangeDetector.measureROIChange(
                                                previous: prevSig,
                                                current: signature,
                                                normalizedBox: rightStrip
                                            )
                                            if !rcRight.isIsolatedBottomIndicatorBlink
                                                && rcRight.changedCells >= 2
                                                && rcRight.meanDiff >= 2.2
                                            {
                                                let lumaRight = RBTranslationChangeDetector.roiLumaRange(
                                                    in: signature,
                                                    normalizedBox: rightStrip
                                                )
                                                if lumaRight.minLuma <= 72
                                                    && (Int(lumaRight.maxPeak) - Int(lumaRight.minLuma)) >= 115
                                                {
                                                    let expanded = lb.union(rightStrip).union(panelBounded).intersection(unit)
                                                    detectedWatch = expanded.isNull ? lb.union(rightStrip) : expanded
                                                }
                                            }
                                        }
                                    }
                                }
                                if let unionCheck = detectedWatch {
                                    let watch = unionCheck.insetBy(dx: -0.04, dy: -0.02).intersection(unit)
                                    growingWatch = watch.isNull ? unionCheck : watch
                                    break
                                }
                            }
                            if let watch = growingWatch {
                                isAwaitingSettle = true
                                activeSettleMaxWaitSeconds = min(maxMotionWaitSeconds, 1.80)
                                activeSettleQuietSeconds = requiredSettleQuietSeconds
                                sawMotionDuringSettle = true
                                motionStartedUptime = nowUptime
                                lastMotionObservedUptime = nowUptime
                                motionWatchROIs = [watch]
                                lastSettlingSignature = signature
                                recentSettlingSignatures.removeAll(keepingCapacity: false)
                                consecutiveUnchangedPasses = 0
                                consecutiveEmptyOutsideScans = 0
                                cadenceHintHandler?(true, 0)
                                metrics.recordFrameSkippedUnchanged()
                                return nil
                            }
                        }

                        let hasPendingRetry = localizedDirtyROI != nil
                        if !justSettled && !hasPendingRetry && (nowUptime - lastOutsideScanUptime) < effectiveOutsideInterval {
                            if eval.changed {
                                pendingOutsideChangeSinceLastScan = true
                            }
                            consecutiveUnchangedPasses = min(consecutiveUnchangedPasses + 1, 20)
                            metrics.recordFrameSkippedUnchanged()
                            cadenceHintHandler?(false, consecutiveUnchangedPasses)
                            return nil
                        }
                        // Compare against `lastOutsideScannedSignature` (NOT a skipped intermediate frame!)
                        // so a newly appeared Yes/No popup or submenu during a skipped tick is NEVER missed,
                        // while strictly excluding locked dialogue zones from moving-sky/cloud scans!
                        if !justSettled,
                           localizedDirtyROI == nil,
                           let prevOutsideSig = lastOutsideScannedSignature ?? previousCommittedSignature,
                           let dirty = RBTranslationChangeDetector.changedBoundingBox(
                               previous: prevOutsideSig,
                               current: signature
                           )
                        {
                            var bandMinY = max(0.0, dirty.minY - 0.08)
                            var bandMaxY = min(1.0, dirty.maxY + 0.08)
                            let minLockedY = stillLockedEntries.map(\.block.sourceNormalizedBox.minY).min() ?? 1.0
                            let maxLockedY = stillLockedEntries.map(\.block.sourceNormalizedBox.maxY).max() ?? 0.0
                            if dirty.maxY <= minLockedY + 0.015 {
                                bandMaxY = min(bandMaxY, max(dirty.maxY, minLockedY - 0.015))
                            } else if dirty.minY >= maxLockedY - 0.015 {
                                bandMinY = max(bandMinY, min(dirty.minY, maxLockedY + 0.015))
                            }
                            let bandHeight = bandMaxY - bandMinY
                            let touchesLockedDialogue = stillLockedEntries.contains { locked in
                                let isDialogueLike = locked.block.menuGroupID == nil
                                    && (locked.block.lineCount >= 2 || locked.block.sourceNormalizedBox.width >= 0.24)
                                guard isDialogueLike else { return false }
                                let b = locked.block.sourceNormalizedBox
                                return b.minY <= bandMaxY + 0.06 && b.maxY >= bandMinY - 0.06
                            }
                            if bandHeight > 0.04,
                               bandHeight < 0.62,
                               !touchesLockedDialogue,
                               (nowUptime - lastFullOutsideScanUptime) < effectiveOutsideInterval * 4.0
                            {
                                localizedDirtyROI = CGRect(x: 0.0, y: bandMinY, width: 1.0, height: bandHeight)
                            }
                        }
                    } else if maxMotionWaitSeconds > 0 {
                        let maxDiff = unlocked.map(\.change.meanDiff).max() ?? 0.0
                        let isCompactMenuOnly = unlocked.allSatisfy {
                            $0.entry.block.lineCount == 1 && $0.entry.block.sourceNormalizedBox.height < 0.11
                        }
                        let globalDiff = previousCommittedSignature.map {
                            RBTranslationChangeDetector.meanAbsoluteDiff(previous: $0, current: signature)
                        } ?? 255.0
                        let isDarkLayoutSwitch = previousCommittedSignature.map {
                            RBTranslationChangeDetector.hasDarkToDarkLayoutShift(previous: $0, current: signature)
                        } ?? false
                        let allUnlockedHaveContrast = unlocked.allSatisfy { item in
                            let luma = RBTranslationChangeDetector.roiLumaRange(
                                in: signature,
                                normalizedBox: item.entry.block.sourceNormalizedBox
                            )
                            return (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65
                        }
                        let hasMenuSiblingsOrGroup = !stillLockedEntries.isEmpty
                            || unlocked.contains { $0.entry.block.menuGroupID != nil }
                        let isSameScreenMenuHighlightMove = isCompactMenuOnly
                            && !eval.majorSceneCut
                            && !isDarkLayoutSwitch
                            && globalDiff < 12.0
                            && allUnlockedHaveContrast
                            && hasMenuSiblingsOrGroup

                        let anyUnlockedLostContrast = unlocked.contains { item in
                            let luma = RBTranslationChangeDetector.roiLumaRange(
                                in: signature,
                                normalizedBox: item.entry.block.sourceNormalizedBox
                            )
                            return (Int(luma.maxPeak) - Int(luma.minLuma)) < 80
                        }
                        func roiMeanLuma(in sig: RBTranslationChangeDetector.Signature, box: CGRect) -> (mean: Double, darkFraction: Double) {
                            let gw = sig.gridWidth
                            let gh = sig.gridHeight
                            let count = sig.grid.count
                            guard gw > 0, gh > 0, count == gw * gh else { return (128.0, 0.0) }
                            let clamped = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                            guard !clamped.isNull, clamped.width > 0.001, clamped.height > 0.001 else { return (128.0, 0.0) }
                            let x0 = max(0, min(gw - 1, Int(floor(clamped.minX * CGFloat(gw)))))
                            let x1 = max(x0, min(gw - 1, Int(ceil(clamped.maxX * CGFloat(gw))) - 1))
                            let y0 = max(0, min(gh - 1, Int(floor(clamped.minY * CGFloat(gh)))))
                            let y1 = max(y0, min(gh - 1, Int(ceil(clamped.maxY * CGFloat(gh))) - 1))
                            var sum = 0
                            var darkCells = 0
                            var samples = 0
                            for gy in y0...y1 {
                                let row = gy * gw
                                for gx in x0...x1 {
                                    let v = Int(sig.grid[row + gx])
                                    sum += v
                                    if v <= 72 { darkCells += 1 }
                                    samples += 1
                                }
                            }
                            guard samples > 0 else { return (128.0, 0.0) }
                            return (Double(sum) / Double(samples), Double(darkCells) / Double(samples))
                        }
                        let anyUnlockedBackgroundPolarityShift = unlocked.contains { item in
                            let box = item.entry.block.sourceNormalizedBox
                            guard item.entry.block.lineCount >= 2 || box.width >= 0.18 || item.entry.block.menuGroupID == nil else { return false }
                            let policy = RBTranslationPanelPolicy.policy(for: item.entry.panelKind)
                            let prevSig = item.entry.lockedSignature
                            if !policy.allowBackgroundPolarityEvict {
                                return RBTranslationChangeDetector.measureDarkInkChange(
                                    previous: prevSig,
                                    current: signature,
                                    normalizedBox: box
                                ).backdropVanished
                            }
                            let prevLuma = RBTranslationChangeDetector.roiLumaRange(in: prevSig, normalizedBox: box)
                            let currLuma = RBTranslationChangeDetector.roiLumaRange(in: signature, normalizedBox: box)
                            let closedDarkPanelToBright = prevLuma.minLuma <= 45 && currLuma.minLuma >= 75
                            let backdropShift = abs(Int(prevLuma.minLuma) - Int(currLuma.minLuma)) >= 30
                            let prevStats = roiMeanLuma(in: prevSig, box: box)
                            let currStats = roiMeanLuma(in: signature, box: box)
                            // Catch solid dark RPG panels (e.g. FF4 blue box mean ~25) closing over textured
                            // stone/airship backgrounds (mean ~110) where mortar shadows keep `currLuma.minLuma` low.
                            let closedDarkPanelByMean = prevStats.darkFraction >= 0.50 && currStats.mean >= prevStats.mean + 35.0
                            return closedDarkPanelToBright || backdropShift || closedDarkPanelByMean
                        }
                        let anyUnlockedDialogueReplaced = !isSameScreenMenuHighlightMove && unlocked.contains { item in
                            let box = item.entry.block.sourceNormalizedBox
                            guard item.entry.block.lineCount >= 2 || box.width >= 0.18 || item.entry.block.menuGroupID == nil else { return false }
                            let policy = RBTranslationPanelPolicy.policy(for: item.entry.panelKind)
                            if policy.useDarkInkStability {
                                return RBTranslationChangeDetector.hasDarkInkChanged(
                                    previous: item.entry.lockedSignature,
                                    current: signature,
                                    normalizedBox: box,
                                    policy: policy
                                )
                            }
                            if item.change.meanDiff >= policy.phaseBReplaceMeanDiff {
                                return true
                            }
                            if item.change.sampleCount >= 8,
                               Double(item.change.changedCells) / Double(item.change.sampleCount) >= policy.phaseBReplaceChangedFraction
                            {
                                return true
                            }
                            // Fallback for solid dark-panel dialogues if locked before panelKind was classified.
                            if item.entry.panelKind == .unknown {
                                let prevStats = roiMeanLuma(in: item.entry.lockedSignature, box: box)
                                if prevStats.darkFraction >= 0.50 {
                                    let darkPolicy = RBTranslationPanelPolicy.policy(for: .opaqueDarkPanel)
                                    if item.change.meanDiff >= darkPolicy.phaseBReplaceMeanDiff {
                                        return true
                                    }
                                    if item.change.sampleCount >= 8,
                                       Double(item.change.changedCells) / Double(item.change.sampleCount) >= darkPolicy.phaseBReplaceChangedFraction
                                    {
                                        return true
                                    }
                                }
                            }
                            return false
                        }
                        let shouldPreserveOverlayDuringSettle = !isSameScreenMenuHighlightMove
                            && !isDarkLayoutSwitch
                            && !eval.majorSceneCut
                            && !anyUnlockedLostContrast
                            && !anyUnlockedBackgroundPolarityShift
                            && !anyUnlockedDialogueReplaced
                            && maxDiff < 18.0

                        let policyPreserveMaxWait = unlocked
                            .map { RBTranslationPanelPolicy.policy(for: $0.entry.panelKind).preserveSettleMaxWait }
                            .max() ?? 0.90
                        activeSettleMaxWaitSeconds = isCompactMenuOnly
                            ? min(maxMotionWaitSeconds, 0.70)
                            : (shouldPreserveOverlayDuringSettle ? min(maxMotionWaitSeconds, policyPreserveMaxWait) : min(maxMotionWaitSeconds, 3.60))
                        activeSettleQuietSeconds = isCompactMenuOnly
                            ? min(requiredSettleQuietSeconds, 0.18)
                            : (shouldPreserveOverlayDuringSettle ? min(requiredSettleQuietSeconds, 0.26) : requiredSettleQuietSeconds)
                        lockedEntries = stillLockedEntries
                        if isSameScreenMenuHighlightMove {
                            pendingHighlightPreservedEntries = unlocked.map(\.entry)
                            lastActiveROIs = (stillLockedEntries + pendingHighlightPreservedEntries).map(\.block.sourceNormalizedBox)
                        } else {
                            pendingHighlightPreservedEntries = []
                            lastActiveROIs = stillLockedEntries.map(\.block.sourceNormalizedBox)
                        }
                        isAwaitingSettle = true
                        sawMotionDuringSettle = false
                        motionStartedUptime = nowUptime
                        lastMotionObservedUptime = nowUptime
                        consecutiveEmptyOutsideScans = 0

                        // Remember the vacated region for a bounded localized retry if the newly revealed
                        // text (e.g. difficulty choices replacing title menu) isn't caught on Pass 1.
                        let unitBounds = CGRect(x: 0, y: 0, width: 1, height: 1)
                        var vacatedUnion = CGRect.null
                        motionWatchROIs = unlocked.map { item in
                            let box = item.entry.block.sourceNormalizedBox
                            vacatedUnion = vacatedUnion.isNull ? box : vacatedUnion.union(box)
                            let expanded = isCompactMenuOnly
                                ? CGRect(
                                    x: box.minX - 0.015,
                                    y: box.minY - 0.01,
                                    width: box.width + 0.03,
                                    height: box.height + 0.02
                                ).intersection(unitBounds)
                                : RBTranslationChangeDetector.expandDarkDialoguePanelBounds(
                                    in: signature,
                                    from: box,
                                    maxExtraHeight: 0.14
                                )
                            return expanded.isNull ? box : expanded
                        }
                        if !isSameScreenMenuHighlightMove, !vacatedUnion.isNull {
                            let expandedVacated = vacatedUnion
                                .insetBy(dx: -0.06, dy: -0.05)
                                .intersection(unitBounds)
                            if !expandedVacated.isNull {
                                pendingVacatedRetryROI = expandedVacated
                                vacatedRetryRemaining = 1
                                vacatedNeedsEnhancedRetry = false
                            }
                        }

                        lastSettlingSignature = signature
                        recentSettlingSignatures.removeAll(keepingCapacity: false)
                        consecutiveUnchangedPasses = 0
                        consecutiveEmptyGameplayPasses = 0
                        cadenceHintHandler?(true, 0)

                        // Never erase well-translated menu entries during a same-screen cursor/highlight move
                        // or wipe an active dialogue overlay on translucent shimmer when high-contrast text
                        // remains in place (clear immediately ONLY when text vanished, layout switched, or major cut).
                        if !isSameScreenMenuHighlightMove
                            && (isDarkLayoutSwitch
                                || eval.majorSceneCut
                                || anyUnlockedLostContrast
                                || anyUnlockedBackgroundPolarityShift
                                || anyUnlockedDialogueReplaced
                                || maxDiff >= 18.0)
                        {
                            let remainingBlocks = stillLockedEntries.map(\.block)
                            let stabilized = stabilizer.update(
                                with: remainingBlocks,
                                clearImmediatelyOnEmpty: true,
                                forceReplace: true
                            )
                            hasVisibleOverlayBlocks = !stabilized.isEmpty
                            return (stabilized, .none)
                        }
                        metrics.recordFrameSkippedUnchanged()
                        return nil
                    }
                } else if maxMotionWaitSeconds > 0,
                          !justSettled,
                          !lastPassWasProvisional,
                          localizedDirtyROI == nil,
                          eval.changed,
                          let prevSig = previousCommittedSignature,
                          let textBoxRegion = RBTranslationChangeDetector.changedHighContrastTextRegion(
                              previous: prevSig,
                              current: signature
                          )
                {
                    // A brand-new localized high-contrast text/dialogue window just appeared over an empty
                    // screen (even if sky/clouds are scrolling simultaneously above!). Probe 1 fast settle tick
                    // (200 ms): static menus translate immediately, while active typewriters wait until
                    // the complete window finishes printing before translating ONCE! Low-contrast scrolling
                    // gameplay terrain is skipped so gameplay backoff continues uninterrupted.
                    let panelWatch = RBTranslationChangeDetector.expandDarkDialoguePanelBounds(
                        in: signature,
                        from: textBoxRegion,
                        maxExtraHeight: 0.22
                    )
                    isAwaitingSettle = true
                    activeSettleMaxWaitSeconds = maxMotionWaitSeconds
                    activeSettleQuietSeconds = requiredSettleQuietSeconds
                    sawMotionDuringSettle = false
                    motionStartedUptime = nowUptime
                    lastMotionObservedUptime = nowUptime
                    motionWatchROIs = [panelWatch]
                    lastSettlingSignature = signature
                    recentSettlingSignatures.removeAll(keepingCapacity: false)
                    consecutiveUnchangedPasses = 0
                    cadenceHintHandler?(true, 0)
                    if hasVisibleOverlayBlocks {
                        let cleared = stabilizer.update(with: [], clearImmediatelyOnEmpty: true, forceReplace: true)
                        hasVisibleOverlayBlocks = false
                        return (cleared, .none)
                    }
                    metrics.recordFrameSkippedUnchanged()
                    return nil
                }
            }
        }
        let highlightPreservedForThisPass = pendingHighlightPreservedEntries
        pendingHighlightPreservedEntries = []
        consecutiveUnchangedPasses = 0
        pendingOutsideChangeSinceLastScan = false
        lastOutsideScanUptime = nowUptime
        if localizedDirtyROI == nil {
            lastFullOutsideScanUptime = nowUptime
        }
        if let signature {
            lastOutsideScannedSignature = signature
        }

        // 2. Apple Vision OCR (localized dirty ROI when applicable, otherwise full active screen).
        let thermalState = ProcessInfo.processInfo.thermalState
        let useFastOCR = Self.shouldUseFastOCR(thermalState: thermalState, forceRefresh: frame.forceRefresh)
        let targetLang = RBTranslationSettings.normalizeLanguageCode(settings.targetLanguage, allowAuto: false)
        if installedLanguagesTarget != targetLang {
            installedSourceLanguages = await translator.installedSourceLanguages(forTarget: targetLang)
            installedLanguagesTarget = targetLang
        }

        let sessionHintLang = (frame.forceRefresh || settings.sourceLanguage != "auto")
            ? nil
            : confirmedSessionSourceLanguage

        if !forceEnhancedLocalizedROI,
           vacatedNeedsEnhancedRetry,
           vacatedRetryRemaining > 0,
           !capturedWhileStillMoving,
           let retryROI = pendingVacatedRetryROI
        {
            vacatedRetryRemaining -= 1
            vacatedNeedsEnhancedRetry = false
            if vacatedRetryRemaining <= 0 {
                pendingVacatedRetryROI = nil
            }
            localizedDirtyROI = retryROI
            forceEnhancedLocalizedROI = true
            metrics.recordRegionDiagnostics(uncertainRetry: 1)
        }

        var totalOCRMs: Double = 0
        var ocrResult: RBTranslationVisionEngine.OCRResult
        if forceEnhancedLocalizedROI, let retryROI = localizedDirtyROI {
            let activeScreens = frame.screens.isEmpty ? [RBTranslationScreenRegion.fullScreen] : frame.screens
            var enhancedLines: [RBRecognizedLine] = []
            var detectedLang: String?
            var enhancedMs: Double = 0
            for screen in activeScreens {
                guard let localROI = RBTranslationVisionEngine.screenLocalROI(for: screen, bufferROI: retryROI) else {
                    continue
                }
                let res = visionEngine.recognizeEnhancedROI(
                    frame: frame,
                    screen: screen,
                    screenROI: localROI,
                    preferredSourceLanguage: settings.sourceLanguage,
                    targetLanguage: targetLang,
                    installedSourceLanguages: installedSourceLanguages,
                    sessionDominantLanguage: sessionHintLang
                )
                enhancedLines.append(contentsOf: res.lines)
                enhancedMs += res.elapsedMs
                if detectedLang == nil {
                    detectedLang = res.detectedLanguage
                }
            }
            ocrResult = RBTranslationVisionEngine.OCRResult(
                lines: enhancedLines,
                detectedLanguage: detectedLang,
                elapsedMs: enhancedMs,
                isLocalizedROI: true
            )
        } else {
            switch frame.payload {
            case let .pixelBuffer(pb):
                ocrResult = visionEngine.recognize(
                    pixelBuffer: pb,
                    screens: frame.screens,
                    preferredSourceLanguage: settings.sourceLanguage,
                    useFastRecognition: useFastOCR,
                    verticallyFlipped: frame.verticallyFlipped,
                    targetLanguage: targetLang,
                    installedSourceLanguages: installedSourceLanguages,
                    sessionDominantLanguage: sessionHintLang,
                    localizedSourceROI: localizedDirtyROI,
                    visualProfile: frame.visualProfile
                )
            case let .cgImage(img):
                ocrResult = visionEngine.recognize(
                    cgImage: img,
                    screens: frame.screens,
                    preferredSourceLanguage: settings.sourceLanguage,
                    useFastRecognition: useFastOCR,
                    verticallyFlipped: frame.verticallyFlipped,
                    targetLanguage: targetLang,
                    installedSourceLanguages: installedSourceLanguages,
                    sessionDominantLanguage: sessionHintLang,
                    localizedSourceROI: localizedDirtyROI,
                    visualProfile: frame.visualProfile
                )
            }
        }
        totalOCRMs += ocrResult.elapsedMs
        if ocrResult.isLocalizedROI {
            metrics.recordRegionDiagnostics(localizedROI: 1)
        }

        // 3. Disambiguate top-3 Vision hypotheses & normalize mid-word casing glitches (`MaJesty` -> `Majesty`)
        //    using on-device UITextChecker, then group OCR lines.
        let needsLineNormalization = ocrResult.lines.contains { line in
            if !line.alternativeTexts.isEmpty { return true }
            return line.text.contains(where: { $0 == "'" || $0 == "’" })
                || line.text.split(whereSeparator: \.isWhitespace).contains { tok in
                    tok.count >= 5 && tok.dropFirst().contains(where: { $0.isASCII && $0.isUppercase }) && tok.contains(where: \.isLowercase)
                }
        }
        let disambiguatedLines: [RBRecognizedLine]
        if needsLineNormalization {
            let langHint = ocrResult.detectedLanguage
                ?? confirmedSessionSourceLanguage
                ?? (settings.sourceLanguage == "auto" ? nil : settings.sourceLanguage)
            disambiguatedLines = await MainActor.run {
                RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
                    ocrResult.lines,
                    languageCode: langHint,
                    visualProfile: frame.visualProfile
                )
            }
        } else {
            disambiguatedLines = ocrResult.lines
        }
        var (rawGrouped, groupDiag) = RBTranslationTextGrouper.groupDetailed(lines: disambiguatedLines)

        // 3a. Bounded EN/Latin -> non-Latin (JA/ZH/KO/RU/AR) script-switch probe:
        //     If a Japanese/Asian game had an English title screen (`confirmedSessionSourceLanguage == "en"`)
        //     and later displays a high-contrast dark dialogue box in Japanese/Chinese/Korean, re-probe once
        //     with non-Latin locales so the Latin lock never blinds subsequent foreign dialogue!
        if settings.sourceLanguage == "auto",
           !capturedWhileStillMoving,
           rawGrouped.isEmpty,
           stillLockedEntries.isEmpty,
           let hint = sessionHintLang,
           !Self.nonLatinGameCodes.contains(hint),
           (wasMajorSceneCut || frame.forceRefresh || (nowUptime - lastScriptSwitchProbeUptime) >= 2.5)
        {
            let looksHighContrastTextFrame: Bool = {
                guard let sig = signature else { return frame.forceRefresh }
                if frame.forceRefresh { return true }
                let peaks = sig.peakGrid.count == sig.grid.count ? sig.peakGrid : sig.grid
                let brightPeakCells = peaks.reduce(into: 0) { count, v in if v >= 120 { count += 1 } }
                let hasDarkBoxFloor = sig.grid.contains { $0 <= 80 }
                return brightPeakCells >= 10 && hasDarkBoxFloor
            }()
            if looksHighContrastTextFrame {
                lastScriptSwitchProbeUptime = nowUptime
                let probeOCR: RBTranslationVisionEngine.OCRResult
                switch frame.payload {
                case let .pixelBuffer(pb):
                    probeOCR = visionEngine.recognize(
                        pixelBuffer: pb,
                        screens: frame.screens,
                        preferredSourceLanguage: settings.sourceLanguage,
                        useFastRecognition: useFastOCR,
                        verticallyFlipped: frame.verticallyFlipped,
                        targetLanguage: targetLang,
                        installedSourceLanguages: installedSourceLanguages,
                        sessionDominantLanguage: nil,
                        localizedSourceROI: nil,
                        visualProfile: frame.visualProfile,
                        forceNonLatinProbe: true
                    )
                case let .cgImage(img):
                    probeOCR = visionEngine.recognize(
                        cgImage: img,
                        screens: frame.screens,
                        preferredSourceLanguage: settings.sourceLanguage,
                        useFastRecognition: useFastOCR,
                        verticallyFlipped: frame.verticallyFlipped,
                        targetLanguage: targetLang,
                        installedSourceLanguages: installedSourceLanguages,
                        sessionDominantLanguage: nil,
                        localizedSourceROI: nil,
                        visualProfile: frame.visualProfile,
                        forceNonLatinProbe: true
                    )
                }
                totalOCRMs += probeOCR.elapsedMs
                if !probeOCR.lines.isEmpty {
                    let (probeGrouped, probeDiag) = RBTranslationTextGrouper.groupDetailed(lines: probeOCR.lines)
                    if !probeGrouped.isEmpty,
                       let detectedScript = probeOCR.detectedLanguage,
                       Self.nonLatinGameCodes.contains(detectedScript)
                    {
                        ocrResult = probeOCR
                        rawGrouped = probeGrouped
                        groupDiag.rejectedHUD += probeDiag.rejectedHUD
                        groupDiag.rejectedLowQuality += probeDiag.rejectedLowQuality
                        groupDiag.mergedCount += probeDiag.mergedCount
                        groupDiag.menuItemsSeparated += probeDiag.menuItemsSeparated
                        confirmedSessionSourceLanguage = detectedScript
                        confirmedSessionLanguageStreak = 1
                        lastDetectedSourceLanguage = detectedScript
                        detectedLanguageHandler?(detectedScript)
                    }
                }
            }
        }

        // Bounded targeted localized retry when a recently vacated text region came back empty
        // (e.g. wide-spaced retro menu options like `Beginner / Normal / Expert` missed on Pass 1).
        let activeVacatedROIForThisPass = pendingVacatedRetryROI
        if let vacatedROI = pendingVacatedRetryROI,
           vacatedRetryRemaining > 0,
           !capturedWhileStillMoving
        {
            let hasReplacementInVacated = rawGrouped.contains { block in
                RBTranslationStabilizer.overlapRatio(block.sourceNormalizedBox, vacatedROI) >= 0.15
            }
            if !hasReplacementInVacated {
                let activeScreens = frame.screens.isEmpty ? [RBTranslationScreenRegion.fullScreen] : frame.screens
                vacatedRetryRemaining -= 1
                vacatedNeedsEnhancedRetry = false
                if vacatedRetryRemaining <= 0 {
                    pendingVacatedRetryROI = nil
                }
                var enhancedLines: [RBRecognizedLine] = []
                for screen in activeScreens {
                    guard let localROI = RBTranslationVisionEngine.screenLocalROI(for: screen, bufferROI: vacatedROI) else {
                        continue
                    }
                    let enhanced = visionEngine.recognizeEnhancedROI(
                        frame: frame,
                        screen: screen,
                        screenROI: localROI,
                        preferredSourceLanguage: settings.sourceLanguage,
                        targetLanguage: targetLang,
                        installedSourceLanguages: installedSourceLanguages,
                        sessionDominantLanguage: sessionHintLang
                    )
                    totalOCRMs += enhanced.elapsedMs
                    enhancedLines.append(contentsOf: enhanced.lines)
                }
                metrics.recordRegionDiagnostics(localizedROI: 1, uncertainRetry: 1)
                if !enhancedLines.isEmpty {
                    let needsEnhancedNorm = enhancedLines.contains { line in
                        if !line.alternativeTexts.isEmpty { return true }
                        return line.text.contains(where: { $0 == "'" || $0 == "’" })
                            || line.text.split(whereSeparator: \.isWhitespace).contains { tok in
                                tok.count >= 5 && tok.dropFirst().contains(where: { $0.isASCII && $0.isUppercase }) && tok.contains(where: \.isLowercase)
                            }
                    }
                    let disambiguatedEnhanced: [RBRecognizedLine]
                    if needsEnhancedNorm {
                        let langHint = confirmedSessionSourceLanguage
                            ?? (settings.sourceLanguage == "auto" ? nil : settings.sourceLanguage)
                        disambiguatedEnhanced = await MainActor.run {
                            RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
                                enhancedLines,
                                languageCode: langHint,
                                visualProfile: frame.visualProfile
                            )
                        }
                    } else {
                        disambiguatedEnhanced = enhancedLines
                    }
                    let (enhancedBlocks, enhancedDiag) = RBTranslationTextGrouper.groupDetailed(lines: disambiguatedEnhanced)
                    groupDiag.rejectedHUD += enhancedDiag.rejectedHUD
                    groupDiag.rejectedLowQuality += enhancedDiag.rejectedLowQuality
                    groupDiag.mergedCount += enhancedDiag.mergedCount
                    groupDiag.menuItemsSeparated += enhancedDiag.menuItemsSeparated
                    for eb in enhancedBlocks {
                        let overlapsExisting = rawGrouped.contains {
                            $0.screenIndex == eb.screenIndex
                                && RBTranslationStabilizer.overlapRatio($0.overlayNormalizedBox, eb.overlayNormalizedBox) >= 0.25
                        }
                        if !overlapsExisting {
                            rawGrouped.append(eb)
                        }
                    }
                }
            }
        }

        // Exclude newly detected OCR blocks overlapping a pixel-unchanged locked block UNLESS the
        // candidate meaningfully expands it (trailing dialogue line finished printing) or has strictly
        // higher OCR quality.
        var grouped: [RBGroupedTextBlock]
        var softlyReplacedLockedEntries: [LockedBlockEntry] = []
        if stillLockedEntries.isEmpty {
            grouped = rawGrouped
        } else {
            var expandedLockedIDs = Set<String>()
            var hardReplacedLockedIDs = Set<String>()
            var filteredCandidates: [RBGroupedTextBlock] = []
            filteredCandidates.reserveCapacity(rawGrouped.count)

            for candidate in rawGrouped {
                let overlappingLocked = stillLockedEntries.filter { locked in
                    locked.block.screenIndex == candidate.screenIndex
                        && RBTranslationStabilizer.overlapRatio(
                            locked.block.overlayNormalizedBox,
                            candidate.overlayNormalizedBox
                        ) >= 0.20
                }
                if overlappingLocked.isEmpty {
                    filteredCandidates.append(candidate)
                    continue
                }
                var anyHardReplace = false
                let expandsOrImprovesAny = overlappingLocked.contains { locked in
                    // Never unlock a pixel-identical settled dialogue just because background clouds triggered
                    // an outside scan whose Vision box jittered! Test the locked interior box, the growth
                    // strips (below AND right), and the expanded candidate region when the dialogue grew cleanly.
                    let regionPixelsActuallyChanged: Bool = {
                        guard let signature else { return true }
                        let lb = locked.block.sourceNormalizedBox
                        let innerChanged = RBTranslationChangeDetector.hasROIChanged(
                            previous: locked.lockedSignature,
                            current: signature,
                            normalizedBox: lb,
                            ignoreBottomIndicatorBlink: true
                        )
                        if innerChanged {
                            return true
                        }
                        let rightW = (lb.width < 0.72 && lb.maxX < 0.90) ? min(1.0 - lb.maxX, 0.35) : 0.0
                        if rightW >= 0.03 {
                            let rightStrip = CGRect(x: lb.maxX, y: lb.minY, width: rightW, height: lb.height)
                            let rcRight = RBTranslationChangeDetector.measureROIChange(
                                previous: locked.lockedSignature,
                                current: signature,
                                normalizedBox: rightStrip
                            )
                            if !rcRight.isIsolatedBottomIndicatorBlink && rcRight.changedCells >= 2 {
                                let lumaRight = RBTranslationChangeDetector.roiLumaRange(
                                    in: signature,
                                    normalizedBox: rightStrip
                                )
                                if (Int(lumaRight.maxPeak) - Int(lumaRight.minLuma)) >= 110 {
                                    return true
                                }
                            }
                        }
                        if candidate.lineCount > locked.block.lineCount
                            || candidate.text.count >= locked.block.sourceText.count + 8
                        {
                            let candidateExpandedChanged = RBTranslationChangeDetector.hasROIChanged(
                                previous: locked.lockedSignature,
                                current: signature,
                                normalizedBox: candidate.sourceNormalizedBox,
                                ignoreBottomIndicatorBlink: true
                            )
                            if candidateExpandedChanged {
                                let lumaCand = RBTranslationChangeDetector.roiLumaRange(
                                    in: signature,
                                    normalizedBox: candidate.sourceNormalizedBox
                                )
                                if (Int(lumaCand.maxPeak) - Int(lumaCand.minLuma)) >= 110 {
                                    return true
                                }
                            }
                        }
                        let belowMinY = min(1.0, lb.maxY + 0.01)
                        let belowHeight = min(1.0 - belowMinY, 0.09)
                        guard belowHeight >= 0.025 else { return false }
                        let belowStrip = CGRect(
                            x: max(0.0, lb.minX - 0.02),
                            y: belowMinY,
                            width: min(1.0 - max(0.0, lb.minX - 0.02), lb.width + 0.04),
                            height: belowHeight
                        )
                        let rcBelow = RBTranslationChangeDetector.measureROIChange(
                            previous: locked.lockedSignature,
                            current: signature,
                            normalizedBox: belowStrip
                        )
                        guard rcBelow.changedCells >= 3 && !rcBelow.isIsolatedBottomIndicatorBlink else {
                            return false
                        }
                        let lumaBelow = RBTranslationChangeDetector.roiLumaRange(in: signature, normalizedBox: belowStrip)
                        return (Int(lumaBelow.maxPeak) - Int(lumaBelow.minLuma)) >= 110
                    }()
                    let scrolledDialoguePage = regionPixelsActuallyChanged
                        && candidate.qualityScore >= 0.62
                        && RBTranslationStabilizer.isScrolledOrDifferentDialogue(
                            previous: locked.block.sourceText,
                            candidate: candidate.text
                        )
                    let genuinelyExpanded = (regionPixelsActuallyChanged && (
                        candidate.lineCount > locked.block.lineCount
                            || candidate.text.count >= locked.block.sourceText.count + 4
                            || candidate.overlayNormalizedBox.height > locked.block.overlayNormalizedBox.height * 1.15
                            || candidate.overlayNormalizedBox.width > locked.block.overlayNormalizedBox.width * 1.18
                    )) || scrolledDialoguePage
                    let strictQualityRecovery = locked.block.qualityScore < 0.65
                        && candidate.qualityScore >= locked.block.qualityScore + 0.15
                    if scrolledDialoguePage || (regionPixelsActuallyChanged && (candidate.lineCount > locked.block.lineCount + 1 || candidate.text.count >= locked.block.sourceText.count + 12)) {
                        anyHardReplace = true
                    }
                    return genuinelyExpanded || strictQualityRecovery
                }
                if expandsOrImprovesAny {
                    for locked in overlappingLocked {
                        expandedLockedIDs.insert(locked.block.stableID)
                        if anyHardReplace {
                            hardReplacedLockedIDs.insert(locked.block.stableID)
                        }
                    }
                    filteredCandidates.append(candidate)
                }
            }

            if !expandedLockedIDs.isEmpty {
                softlyReplacedLockedEntries = stillLockedEntries.filter {
                    expandedLockedIDs.contains($0.block.stableID) && !hardReplacedLockedIDs.contains($0.block.stableID)
                }
                stillLockedEntries.removeAll { expandedLockedIDs.contains($0.block.stableID) }
            }
            grouped = filteredCandidates
        }

        let resolvedSource = ocrResult.detectedLanguage
            ?? confirmedSessionSourceLanguage
            ?? (settings.sourceLanguage == "auto" ? nil : RBTranslationSettings.normalizeLanguageCode(settings.sourceLanguage, allowAuto: false))
        let targetIsRTL = RBTranslationLocale.isRightToLeft(language: targetLang)

        // 3b. Session proper-noun OCR repair (e.g. `"Earon"` -> `"Baron"`, `"Saigan:"` -> `"Baigan:"`)
        //     against confirmed TitleCase names already observed in this session, followed by
        //     orthographic quality check (Apple UITextChecker on MainActor, < 0.1 ms) + bounded localized
        //     second-pass OCR strictly on the worst uncertain region.
        if !grouped.isEmpty, !sessionTitleCaseProperNouns.isEmpty {
            let knownNouns = sessionTitleCaseProperNouns
            let flatSegTexts = grouped.flatMap { $0.segments.map(\.text) }
            let repairedSegTexts = await MainActor.run {
                RBTranslationVisionEngine.repairSessionProperNounsOnMain(
                    flatSegTexts,
                    knownProperNouns: knownNouns,
                    languageCode: resolvedSource
                )
            }
            var cursor = 0
            for idx in grouped.indices {
                let block = grouped[idx]
                let segCount = block.segments.count
                guard cursor + segCount <= repairedSegTexts.count else { break }
                var changed = false
                var patchedSegments: [RBStructuredTextSegment] = []
                patchedSegments.reserveCapacity(segCount)
                for seg in block.segments {
                    let fixed = repairedSegTexts[cursor]
                    cursor += 1
                    if fixed != seg.text { changed = true }
                    patchedSegments.append(
                        RBStructuredTextSegment(
                            leadingMarker: seg.leadingMarker,
                            text: fixed,
                            trailingSeparator: seg.trailingSeparator,
                            screenNormalizedBox: seg.screenNormalizedBox
                        )
                    )
                }
                if changed {
                    let rebuiltText = patchedSegments.map { $0.leadingMarker + $0.text + $0.trailingSeparator }.joined()
                    grouped[idx] = RBGroupedTextBlock(
                        id: block.id,
                        text: rebuiltText,
                        averageConfidence: block.averageConfidence,
                        screenNormalizedBox: block.screenNormalizedBox,
                        overlayNormalizedBox: block.overlayNormalizedBox,
                        screenIndex: block.screenIndex,
                        screenOutputRect: block.screenOutputRect,
                        lineCount: block.lineCount,
                        sourceNormalizedBox: block.sourceNormalizedBox,
                        segments: patchedSegments,
                        textAlignment: block.textAlignment,
                        qualityScore: RBTranslationVisionEngine.structuralOCRQualityScore(
                            text: rebuiltText,
                            confidence: block.averageConfidence
                        ),
                        menuGroupID: block.menuGroupID
                    )
                }
            }
        }
        var blockQualities: [Double] = []
        var blockSevereTokens: [[String]] = []
        var blockAllMisspelledTokens: [[String]] = []
        var blockSpellDiags: [RBTranslationVisionEngine.SpellDiagnostics] = []
        if !grouped.isEmpty {
            let blockTexts = grouped.map(\.text)
            var spellDiags = await MainActor.run {
                RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                    texts: blockTexts,
                    languageCode: resolvedSource,
                    visualProfile: frame.visualProfile
                )
            }
            func combinedBlockQuality(_ block: RBGroupedTextBlock, _ diag: RBTranslationVisionEngine.SpellDiagnostics) -> Double {
                var q = min(max(block.qualityScore * 0.65 + diag.score * 0.35, 0.0), 1.0)
                if diag.hasSevereCorruption {
                    q = min(q, 0.42)
                }
                return q
            }
            blockQualities = zip(grouped, spellDiags).map(combinedBlockQuality)
            blockSevereTokens = spellDiags.map(\.severeMisspelledTokens)
            blockAllMisspelledTokens = spellDiags.map(\.allMisspelledTokens)

            // Perform at most 1 bounded localized enhanced retry on the most uncertain block (or its
            // specific corrupted sub-segment when a dialogue box has one clean + one corrupted sentence,
            // or a single misspelled word like "putton" / "uato" on a retro bitmap font).
            if !capturedWhileStillMoving,
               staticRetryCountForCurrentScene < 2,
               let worstIdx = blockQualities.indices.min(by: { blockQualities[$0] < blockQualities[$1] }),
               (blockQualities[worstIdx] < 0.72 || spellDiags[worstIdx].misspelledWords >= 1)
            {
                let uncertainBlock = grouped[worstIdx]
                if let matchingScreen = frame.screens.first(where: { $0.screenIndex == uncertainBlock.screenIndex }) ?? frame.screens.first {
                    staticRetryCountForCurrentScene += 1
                    var targetScreenROI = uncertainBlock.screenNormalizedBox
                    var targetedBadSegIdx: Int?
                    if uncertainBlock.segments.count >= 2 {
                        let segTexts = uncertainBlock.segments.map(\.text)
                        let segDiags = await MainActor.run {
                            RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                texts: segTexts,
                                languageCode: resolvedSource,
                                visualProfile: frame.visualProfile
                            )
                        }
                        if let badSegIdx = segDiags.firstIndex(where: { $0.hasSevereCorruption || $0.score < 0.60 || $0.misspelledWords >= 1 }),
                           let segBox = uncertainBlock.segments[badSegIdx].screenNormalizedBox
                        {
                            targetScreenROI = segBox
                            targetedBadSegIdx = badSegIdx
                        }
                    }
                    let unitBoundsROI = CGRect(x: 0, y: 0, width: 1, height: 1)
                    var expandedROI = targetScreenROI
                        .insetBy(dx: -0.04, dy: -0.03)
                        .intersection(unitBoundsROI)
                    if let badSegIdx = targetedBadSegIdx {
                        // Strictly clamp vertical crop between adjacent segments so Pass 2 never
                        // re-captures and duplicates the previous segment's tail line ("power.").
                        let minAllowedY = badSegIdx > 0
                            ? (uncertainBlock.segments[badSegIdx - 1].screenNormalizedBox?.maxY ?? 0.0)
                            : 0.0
                        let maxAllowedY = (badSegIdx + 1 < uncertainBlock.segments.count)
                            ? (uncertainBlock.segments[badSegIdx + 1].screenNormalizedBox?.minY ?? 1.0)
                            : 1.0
                        let clampedMinY = min(targetScreenROI.minY, max(0.0, min(expandedROI.minY, targetScreenROI.minY), minAllowedY - 0.002))
                        let clampedMaxY = max(targetScreenROI.maxY, min(1.0, max(expandedROI.maxY, targetScreenROI.maxY), maxAllowedY + 0.002))
                        if clampedMaxY - clampedMinY >= 0.02 {
                            expandedROI = CGRect(
                                x: expandedROI.minX,
                                y: clampedMinY,
                                width: expandedROI.width,
                                height: clampedMaxY - clampedMinY
                            ).intersection(unitBoundsROI)
                        } else {
                            expandedROI = targetScreenROI
                        }
                    }
                    let refinedOCR = visionEngine.recognizeEnhancedROI(
                        frame: frame,
                        screen: matchingScreen,
                        screenROI: expandedROI,
                        preferredSourceLanguage: settings.sourceLanguage,
                        targetLanguage: targetLang,
                        installedSourceLanguages: installedSourceLanguages,
                        sessionDominantLanguage: sessionHintLang ?? resolvedSource
                    )
                    totalOCRMs += refinedOCR.elapsedMs
                    metrics.recordRegionDiagnostics(localizedROI: 1, uncertainRetry: 1)

                    if !refinedOCR.lines.isEmpty {
                        let needsRefinedNorm = refinedOCR.lines.contains { line in
                            if !line.alternativeTexts.isEmpty { return true }
                            return line.text.contains(where: { $0 == "'" || $0 == "’" })
                                || line.text.split(whereSeparator: \.isWhitespace).contains { tok in
                                    tok.count >= 5 && tok.dropFirst().contains(where: { $0.isASCII && $0.isUppercase }) && tok.contains(where: \.isLowercase)
                                }
                        }
                        let resolvedRefinedLines: [RBRecognizedLine]
                        if needsRefinedNorm {
                            resolvedRefinedLines = await MainActor.run {
                                RBTranslationVisionEngine.resolveBestLineCandidatesOnMain(
                                    refinedOCR.lines,
                                    languageCode: resolvedSource,
                                    visualProfile: frame.visualProfile
                                )
                            }
                        } else {
                            resolvedRefinedLines = refinedOCR.lines
                        }
                        let linesForGrouping: [RBRecognizedLine]
                        if targetedBadSegIdx != nil {
                            let filtered = resolvedRefinedLines.filter { line in
                                let my = line.screenNormalizedBox.midY
                                return my >= targetScreenROI.minY - 0.008 && my <= targetScreenROI.maxY + 0.008
                            }
                            linesForGrouping = filtered.isEmpty ? resolvedRefinedLines : filtered
                        } else {
                            linesForGrouping = resolvedRefinedLines
                        }
                        let (refinedBlocks, _) = RBTranslationTextGrouper.groupDetailed(lines: linesForGrouping)
                        if !refinedBlocks.isEmpty {
                            let refinedDiags = await MainActor.run {
                                RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                    texts: refinedBlocks.map(\.text),
                                    languageCode: resolvedSource,
                                    visualProfile: frame.visualProfile
                                )
                            }
                            let refinedQualities = zip(refinedBlocks, refinedDiags).map(combinedBlockQuality)
                            let avgRefinedQuality = refinedQualities.reduce(0.0, +) / Double(refinedQualities.count)
                            let targetedSingleSegment = (targetedBadSegIdx != nil)
                            if targetedSingleSegment {
                                // Only substitute if the refined sub-segment came back cleanly without severe corruption.
                                if let cleanSub = refinedBlocks.first,
                                   refinedBlocks.count == 1,
                                   !refinedDiags[0].hasSevereCorruption,
                                   refinedQualities[0] >= 0.65
                                {
                                    var cleanSubText = cleanSub.text
                                    if let badIdx = targetedBadSegIdx, badIdx > 0 {
                                        let prevTextNorm = RBTranslationCache.normalizeTextForKey(uncertainBlock.segments[badIdx - 1].text)
                                            .trimmingCharacters(in: .whitespacesAndNewlines)
                                        if !prevTextNorm.isEmpty,
                                           cleanSubText.lowercased().hasPrefix(prevTextNorm.lowercased())
                                        {
                                            let stripped = String(cleanSubText.dropFirst(prevTextNorm.count))
                                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                            if !stripped.isEmpty {
                                                cleanSubText = stripped
                                            }
                                        }
                                    }
                                    let patchedSegments = uncertainBlock.segments.map { seg -> RBStructuredTextSegment in
                                        if seg.screenNormalizedBox == targetScreenROI {
                                            return RBStructuredTextSegment(
                                                leadingMarker: seg.leadingMarker,
                                                text: cleanSubText,
                                                trailingSeparator: seg.trailingSeparator,
                                                screenNormalizedBox: seg.screenNormalizedBox
                                            )
                                        }
                                        return seg
                                    }
                                    let rebuiltText = patchedSegments.map { $0.leadingMarker + $0.text + $0.trailingSeparator }.joined()
                                    let rebuiltBlock = RBGroupedTextBlock(
                                        id: uncertainBlock.id,
                                        text: rebuiltText,
                                        averageConfidence: max(uncertainBlock.averageConfidence, cleanSub.averageConfidence),
                                        screenNormalizedBox: uncertainBlock.screenNormalizedBox,
                                        overlayNormalizedBox: uncertainBlock.overlayNormalizedBox,
                                        screenIndex: uncertainBlock.screenIndex,
                                        screenOutputRect: uncertainBlock.screenOutputRect,
                                        lineCount: uncertainBlock.lineCount,
                                        sourceNormalizedBox: uncertainBlock.sourceNormalizedBox,
                                        segments: patchedSegments,
                                        textAlignment: uncertainBlock.textAlignment,
                                        qualityScore: RBTranslationVisionEngine.structuralOCRQualityScore(
                                            text: rebuiltText,
                                            confidence: max(uncertainBlock.averageConfidence, cleanSub.averageConfidence)
                                        ),
                                        menuGroupID: uncertainBlock.menuGroupID
                                    )
                                    let rebuiltDiag = await MainActor.run {
                                        RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                            texts: [rebuiltText],
                                            languageCode: resolvedSource,
                                            visualProfile: frame.visualProfile
                                        ).first ?? .clean
                                    }
                                    grouped[worstIdx] = rebuiltBlock
                                    spellDiags[worstIdx] = rebuiltDiag
                                    blockQualities[worstIdx] = combinedBlockQuality(rebuiltBlock, rebuiltDiag)
                                    blockSevereTokens[worstIdx] = rebuiltDiag.severeMisspelledTokens
                                    blockAllMisspelledTokens[worstIdx] = rebuiltDiag.allMisspelledTokens
                                }
                            } else if avgRefinedQuality > blockQualities[worstIdx] + 0.04 {
                                // Preserve menu group membership when replacing a single uncertain sibling option.
                                let preservedMenuGroup = uncertainBlock.menuGroupID
                                let patchedRefined: [RBGroupedTextBlock]
                                if let preservedMenuGroup, refinedBlocks.count == 1 {
                                    let only = refinedBlocks[0]
                                    patchedRefined = [
                                        RBGroupedTextBlock(
                                            id: only.id,
                                            text: only.text,
                                            averageConfidence: only.averageConfidence,
                                            screenNormalizedBox: only.screenNormalizedBox,
                                            overlayNormalizedBox: only.overlayNormalizedBox,
                                            screenIndex: only.screenIndex,
                                            screenOutputRect: only.screenOutputRect,
                                            lineCount: only.lineCount,
                                            sourceNormalizedBox: only.sourceNormalizedBox,
                                            segments: only.segments,
                                            textAlignment: only.textAlignment,
                                            qualityScore: only.qualityScore,
                                            menuGroupID: only.menuGroupID ?? preservedMenuGroup
                                        )
                                    ]
                                } else {
                                    patchedRefined = refinedBlocks
                                }
                                grouped.remove(at: worstIdx)
                                spellDiags.remove(at: worstIdx)
                                blockQualities.remove(at: worstIdx)
                                blockSevereTokens.remove(at: worstIdx)
                                blockAllMisspelledTokens.remove(at: worstIdx)
                                grouped.insert(contentsOf: patchedRefined, at: worstIdx)
                                spellDiags.insert(contentsOf: refinedDiags, at: worstIdx)
                                blockQualities.insert(contentsOf: refinedQualities, at: worstIdx)
                                blockSevereTokens.insert(contentsOf: refinedDiags.map(\.severeMisspelledTokens), at: worstIdx)
                                blockAllMisspelledTokens.insert(contentsOf: refinedDiags.map(\.allMisspelledTokens), at: worstIdx)
                            }
                        }
                    }
                }
            }

            // Publication quality gate with partial-segment isolation:
            // - If a multi-segment dialogue block has a clean sentence AND a persistently corrupted sentence
            //   (e.g. "Press B Button to enter any letter you select." + "Press goosencefitten letter entry."),
            //   isolate and translate ONLY the clean sentence at its own exact box, leaving the corrupted
            //   part visible in original without ever inventing missing text.
            // - If the corruption cannot be isolated (single segment or all segments bad), suppress the
            //   entire block before display AND before caching.
            var cleanBlocks: [RBGroupedTextBlock] = []
            var cleanQualities: [Double] = []
            var cleanSevereTokens: [[String]] = []
            var cleanAllMisspelledTokens: [[String]] = []
            var cleanSpellDiags: [RBTranslationVisionEngine.SpellDiagnostics] = []
            cleanBlocks.reserveCapacity(grouped.count)
            cleanQualities.reserveCapacity(grouped.count)
            cleanSevereTokens.reserveCapacity(grouped.count)
            cleanAllMisspelledTokens.reserveCapacity(grouped.count)
            cleanSpellDiags.reserveCapacity(grouped.count)
            for (idx, block) in grouped.enumerated() {
                let q = blockQualities[idx]
                let diag = spellDiags[idx]
                if q < 0.48 || diag.hasSevereCorruption {
                    if block.segments.count >= 2 {
                        let segTexts = block.segments.map(\.text)
                        let segDiags = await MainActor.run {
                            RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                texts: segTexts,
                                languageCode: resolvedSource,
                                visualProfile: frame.visualProfile
                            )
                        }
                        let matchingScreen = frame.screens.first(where: { $0.screenIndex == block.screenIndex }) ?? frame.screens.first
                        if let isolated = Self.isolateCleanSegments(
                            in: block,
                            segmentDiagnostics: segDiags,
                            matchingScreen: matchingScreen
                        ) {
                            let isoDiag = await MainActor.run {
                                RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                    texts: [isolated.text],
                                    languageCode: resolvedSource,
                                    visualProfile: frame.visualProfile
                                ).first ?? .clean
                            }
                            let isoQ = combinedBlockQuality(isolated, isoDiag)
                            if isoQ >= 0.48 && !isoDiag.hasSevereCorruption {
                                cleanBlocks.append(isolated)
                                cleanQualities.append(isoQ)
                                cleanSevereTokens.append(isoDiag.severeMisspelledTokens)
                                cleanAllMisspelledTokens.append(isoDiag.allMisspelledTokens)
                                cleanSpellDiags.append(isoDiag)
                                continue
                            }
                        }
                    }
                    // Preserve standalone 1-word menu options with a single confusable retro OCR glitch
                    // (e.g. `"Memo"` misread as `"Meno"` / `"Merno"`) when they uniquely match the UI glossary.
                    if block.segments.count == 1,
                       block.text.split(whereSeparator: \.isWhitespace).count == 1
                    {
                        let fuzzyCtx = RBTranslationGlossary.Context(
                            gameId: gameId,
                            gameTitle: gameTitle,
                            isMenuOrShortLabel: true,
                            screenSiblingTexts: []
                        )
                        let blockSingleText = block.text
                        let hasUniqueGlossaryRecovery = await MainActor.run {
                            RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(
                                text: blockSingleText,
                                sourceLanguage: resolvedSource,
                                targetLanguage: targetLang,
                                context: fuzzyCtx
                            ) != nil
                        }
                        if hasUniqueGlossaryRecovery {
                            cleanBlocks.append(block)
                            cleanQualities.append(max(q, 0.78))
                            cleanSevereTokens.append([])
                            cleanAllMisspelledTokens.append([])
                            cleanSpellDiags.append(.clean)
                            continue
                        }
                    }
                    groupDiag.rejectedLowQuality += 1
                    continue
                }
                cleanBlocks.append(block)
                cleanQualities.append(q)
                cleanSevereTokens.append(diag.severeMisspelledTokens)
                cleanAllMisspelledTokens.append(diag.allMisspelledTokens)
                cleanSpellDiags.append(diag)
                // Record confirmed TitleCase proper nouns & speaker names from clean passes so subsequent
                // 1-char retro glyph misreads (`"Earon"` -> `"Baron"`, `"Saigan:"` -> `"Baigan:"`) self-heal,
                // and persist them per game in the background so future sessions heal on line 1.
                if q >= 0.76 && !diag.hasSevereCorruption && diag.misspelledWords == 0 && sessionTitleCaseProperNouns.count < 32 {
                    var newlyConfirmedTitleCase: [String] = []
                    for candidateName in RBTranslationTextGrouper.extractSessionTitleCaseProperNouns(from: block.text) {
                        guard sessionTitleCaseProperNouns.count < 32 else { break }
                        let conflictsWithExisting = sessionTitleCaseProperNouns.contains { existing in
                            existing == candidateName || RBTranslationGlossary.isSingleConfusableRetroGlyphDiff(existing, candidateName)
                        }
                        if !conflictsWithExisting {
                            sessionTitleCaseProperNouns.insert(candidateName)
                            newlyConfirmedTitleCase.append(candidateName)
                        }
                    }
                    if !newlyConfirmedTitleCase.isEmpty {
                        profileStore.recordConfirmedProperNouns(
                            titleCase: newlyConfirmedTitleCase,
                            forGameScope: gameScopeKey
                        )
                    }
                }
            }
            grouped = cleanBlocks
            blockQualities = cleanQualities
            blockSevereTokens = cleanSevereTokens
            blockAllMisspelledTokens = cleanAllMisspelledTokens
            blockSpellDiags = cleanSpellDiags

            // Only on mid-typing provisional captures (`capturedWhileStillMoving`), strip trailing
            // half-typed fragments so incomplete words ("But fir", "Now, al") never translate.
            if capturedWhileStillMoving && !grouped.isEmpty {
                var trimmedBlocks: [RBGroupedTextBlock] = []
                var trimmedQualities: [Double] = []
                var trimmedSevere: [[String]] = []
                var trimmedAll: [[String]] = []
                var trimmedDiags: [RBTranslationVisionEngine.SpellDiagnostics] = []
                for (idx, block) in grouped.enumerated() {
                    guard let trimmedBlock = RBTranslationTextGrouper.trimUnfinishedTypewriterTail(in: block) else {
                        continue
                    }
                    if trimmedBlock.text != block.text {
                        let newDiag = await MainActor.run {
                            RBTranslationVisionEngine.evaluateSpellDiagnosticsOnMain(
                                texts: [trimmedBlock.text],
                                languageCode: resolvedSource,
                                visualProfile: frame.visualProfile
                            ).first ?? .clean
                        }
                        let newQ = combinedBlockQuality(trimmedBlock, newDiag)
                        guard newQ >= 0.64 && newDiag.misspelledWords == 0 && !newDiag.hasSevereCorruption else { continue }
                        trimmedBlocks.append(trimmedBlock)
                        trimmedQualities.append(newQ)
                        trimmedSevere.append(newDiag.severeMisspelledTokens)
                        trimmedAll.append(newDiag.allMisspelledTokens)
                        trimmedDiags.append(newDiag)
                    } else {
                        let q = blockQualities[idx]
                        let d = blockSpellDiags[idx]
                        guard q >= 0.64 && d.misspelledWords == 0 && !d.hasSevereCorruption else { continue }
                        trimmedBlocks.append(block)
                        trimmedQualities.append(q)
                        trimmedSevere.append(blockSevereTokens[idx])
                        trimmedAll.append(blockAllMisspelledTokens[idx])
                        trimmedDiags.append(d)
                    }
                }
                grouped = trimmedBlocks
                blockQualities = trimmedQualities
                blockSevereTokens = trimmedSevere
                blockAllMisspelledTokens = trimmedAll
                blockSpellDiags = trimmedDiags
                if grouped.isEmpty && !wasMajorSceneCut && !rawGrouped.isEmpty, let signature {
                    let anyStillHighContrast = rawGrouped.contains { block in
                        let luma = RBTranslationChangeDetector.roiLumaRange(
                            in: signature,
                            normalizedBox: block.sourceNormalizedBox
                        )
                        return (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65
                    }
                    if anyStillHighContrast {
                        clearImmediatelyOnEmpty = false
                    }
                }
            }
        }

        metrics.recordRegionDiagnostics(
            rejectedHUD: groupDiag.rejectedHUD,
            rejectedLowQuality: groupDiag.rejectedLowQuality,
            merged: groupDiag.mergedCount,
            menuSeparated: groupDiag.menuItemsSeparated
        )

        // Target-language sanity guard in Auto mode: prevent false translation on native French/target-language
        // short screens or mixed French+symbol overlays verified via on-device UITextChecker dictionaries.
        if settings.sourceLanguage == "auto",
           let detectedSrc = resolvedSource,
           detectedSrc != targetLang,
           !grouped.isEmpty,
           !Self.nonLatinGameCodes.contains(targetLang)
        {
            let allTexts = grouped.map(\.text)
            let screenIsAlreadyTarget = await MainActor.run {
                RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                    texts: allTexts,
                    sourceLanguage: detectedSrc,
                    targetLanguage: targetLang
                )
            }
            if screenIsAlreadyTarget {
                lastDetectedSourceLanguage = targetLang
                detectedLanguageHandler?(targetLang)
                grouped = []
                blockQualities = []
                blockSevereTokens = []
                blockAllMisspelledTokens = []
                blockSpellDiags = []
            } else {
                let candidateIndices = grouped.indices.filter {
                    grouped[$0].text.split(whereSeparator: \.isWhitespace).count >= 2
                }
                if !candidateIndices.isEmpty {
                    let flags = await MainActor.run {
                        candidateIndices.map { idx in
                            RBTranslationVisionEngine.isAlreadyInTargetLanguageOnMain(
                                texts: [grouped[idx].text],
                                sourceLanguage: detectedSrc,
                                targetLanguage: targetLang
                            )
                        }
                    }
                    var dropSet = Set<Int>()
                    for (idx, isTarget) in zip(candidateIndices, flags) where isTarget {
                        dropSet.insert(idx)
                    }
                    if !dropSet.isEmpty {
                        var nextGrouped: [RBGroupedTextBlock] = []
                        var nextQualities: [Double] = []
                        var nextSevere: [[String]] = []
                        var nextAllMisspelled: [[String]] = []
                        var nextDiags: [RBTranslationVisionEngine.SpellDiagnostics] = []
                        for i in grouped.indices where !dropSet.contains(i) {
                            nextGrouped.append(grouped[i])
                            nextQualities.append(blockQualities[i])
                            nextSevere.append(blockSevereTokens[i])
                            nextAllMisspelled.append(blockAllMisspelledTokens[i])
                            if i < blockSpellDiags.count {
                                nextDiags.append(blockSpellDiags[i])
                            }
                        }
                        grouped = nextGrouped
                        blockQualities = nextQualities
                        blockSevereTokens = nextSevere
                        blockAllMisspelledTokens = nextAllMisspelled
                        blockSpellDiags = nextDiags
                    }
                }
            }
        }

        guard !grouped.isEmpty else {
            if !wasMajorSceneCut, let signature {
                for softLocked in softlyReplacedLockedEntries {
                    let rc = RBTranslationChangeDetector.measureROIChange(
                        previous: softLocked.lockedSignature,
                        current: signature,
                        normalizedBox: softLocked.block.sourceNormalizedBox
                    )
                    let luma = RBTranslationChangeDetector.roiLumaRange(
                        in: signature,
                        normalizedBox: softLocked.block.sourceNormalizedBox
                    )
                    let roiQuietOrMinor = rc.isIsolatedBottomIndicatorBlink || rc.meanDiff < 4.5
                    if roiQuietOrMinor && (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65 {
                        stillLockedEntries.append(softLocked)
                    }
                }
            }
            let shouldForceEmptyReplace = frame.forceRefresh || (!capturedWhileStillMoving && lastPassWasProvisional)
            if capturedWhileStillMoving && !wasMajorSceneCut && !rawGrouped.isEmpty && !frame.forceRefresh, let signature {
                let anyStillHighContrast = rawGrouped.contains { block in
                    let luma = RBTranslationChangeDetector.roiLumaRange(
                        in: signature,
                        normalizedBox: block.sourceNormalizedBox
                    )
                    return (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65
                }
                if anyStillHighContrast {
                    clearImmediatelyOnEmpty = false
                }
            }
            let reconciled = reconcilePreservedHighlightEntries(
                baseBlocks: stillLockedEntries.map(\.block),
                preserved: highlightPreservedForThisPass,
                stillLocked: stillLockedEntries,
                rawGrouped: rawGrouped,
                signature: signature,
                previousCommittedSignature: previousCommittedSignature,
                wasMajorSceneCut: wasMajorSceneCut
            )
            let stabilized = stabilizer.update(
                with: reconciled.blocks,
                clearImmediatelyOnEmpty: clearImmediatelyOnEmpty,
                forceReplace: shouldForceEmptyReplace
            )
            hasVisibleOverlayBlocks = !stabilized.isEmpty
            if stabilizer.lastStableTranslationChanges > 0 {
                metrics.recordRegionDiagnostics(stableTranslationChanges: stabilizer.lastStableTranslationChanges)
            }
            finalizeVacatedRetryTracking(
                stabilized: stabilized,
                activeVacatedROI: activeVacatedROIForThisPass,
                capturedWhileStillMoving: capturedWhileStillMoving
            )
            if stabilized.isEmpty {
                lockedEntries = []
                lastActiveROIs = []
                if !capturedWhileStillMoving && !rawGrouped.isEmpty && groupDiag.rejectedLowQuality > 0 && staticRetryCountForCurrentScene < 2 {
                    staticRetryCountForCurrentScene += 1
                    staticRejectedRetryRemaining = 1
                    var rejectedUnion = CGRect.null
                    for b in rawGrouped {
                        rejectedUnion = rejectedUnion.isNull ? b.sourceNormalizedBox : rejectedUnion.union(b.sourceNormalizedBox)
                    }
                    if !rejectedUnion.isNull {
                        pendingStaticRetryROI = rejectedUnion.insetBy(dx: -0.04, dy: -0.03).intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                    }
                }
            } else {
                var priorByID = Dictionary(
                    uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.lockedSignature) }
                )
                for (id, sig) in reconciled.signatureOverrides {
                    priorByID[id] = sig
                }
                if let signature {
                    let priorPanelByID = Dictionary(
                        uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.panelKind) }
                    )
                    lockedEntries = stabilized.map { block in
                        let lockedSig = priorByID[block.stableID] ?? signature
                        let panelKind = priorPanelByID[block.stableID]
                            ?? resolvePanelKind(in: lockedSig, normalizedBox: block.sourceNormalizedBox)
                        return LockedBlockEntry(block: block, lockedSignature: lockedSig, panelKind: panelKind)
                    }
                } else {
                    lockedEntries = stillLockedEntries
                }
                lastActiveROIs = stabilized.map(\.sourceNormalizedBox)
                staticRejectedRetryRemaining = 0
                pendingStaticRetryROI = nil
            }
            if stabilized.isEmpty && rawGrouped.isEmpty && !capturedWhileStillMoving && !frame.forceRefresh && !wasMajorSceneCut && pendingVacatedRetryROI == nil {
                consecutiveEmptyGameplayPasses = min(consecutiveEmptyGameplayPasses + 1, 20)
            } else {
                consecutiveEmptyGameplayPasses = 0
            }
            if !stillLockedEntries.isEmpty && !capturedWhileStillMoving && !frame.forceRefresh && !justSettled {
                consecutiveEmptyOutsideScans = min(consecutiveEmptyOutsideScans + 1, 6)
            }
            lastPassWasProvisional = capturedWhileStillMoving
            let totalMs = (ProcessInfo.processInfo.systemUptime - frame.capturedAtUptime) * 1000.0
            metrics.recordPipelinePass(
                ocrMs: totalOCRMs,
                translationMs: nil,
                endToEndMs: totalMs,
                hits: 0,
                misses: 0
            )
            cadenceHintHandler?(capturedWhileStillMoving, max(consecutiveUnchangedPasses, consecutiveEmptyGameplayPasses))
            return (stabilized, (frame.forceRefresh && stabilized.isEmpty) ? .noTextDetected : .none)
        }

        // If the recognized text is genuinely already in the user's target language, skip translating.
        if let resolvedSource, resolvedSource == targetLang {
            lastDetectedSourceLanguage = targetLang
            detectedLanguageHandler?(targetLang)
            let shouldForceSameLangReplace = frame.forceRefresh || (!capturedWhileStillMoving && lastPassWasProvisional)
            let reconciled = reconcilePreservedHighlightEntries(
                baseBlocks: stillLockedEntries.map(\.block),
                preserved: highlightPreservedForThisPass,
                stillLocked: stillLockedEntries,
                rawGrouped: rawGrouped,
                signature: signature,
                previousCommittedSignature: previousCommittedSignature,
                wasMajorSceneCut: wasMajorSceneCut
            )
            let stabilized = stabilizer.update(
                with: reconciled.blocks,
                clearImmediatelyOnEmpty: clearImmediatelyOnEmpty,
                forceReplace: shouldForceSameLangReplace
            )
            hasVisibleOverlayBlocks = !stabilized.isEmpty
            finalizeVacatedRetryTracking(
                stabilized: stabilized,
                activeVacatedROI: activeVacatedROIForThisPass,
                capturedWhileStillMoving: capturedWhileStillMoving
            )
            if stabilized.isEmpty {
                lockedEntries = []
                lastActiveROIs = []
            } else {
                var priorByID = Dictionary(
                    uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.lockedSignature) }
                )
                for (id, sig) in reconciled.signatureOverrides {
                    priorByID[id] = sig
                }
                if let signature {
                    let priorPanelByID = Dictionary(
                        uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.panelKind) }
                    )
                    lockedEntries = stabilized.map { block in
                        let lockedSig = priorByID[block.stableID] ?? signature
                        let panelKind = priorPanelByID[block.stableID]
                            ?? resolvePanelKind(in: lockedSig, normalizedBox: block.sourceNormalizedBox)
                        return LockedBlockEntry(block: block, lockedSignature: lockedSig, panelKind: panelKind)
                    }
                } else {
                    lockedEntries = stillLockedEntries
                }
                lastActiveROIs = stabilized.map(\.sourceNormalizedBox)
                staticRejectedRetryRemaining = 0
                pendingStaticRetryROI = nil
            }
            lastPassWasProvisional = capturedWhileStillMoving
            let totalMs = (ProcessInfo.processInfo.systemUptime - frame.capturedAtUptime) * 1000.0
            metrics.recordPipelinePass(
                ocrMs: totalOCRMs,
                translationMs: nil,
                endToEndMs: totalMs,
                hits: 0,
                misses: 0
            )
            cadenceHintHandler?(capturedWhileStillMoving, 0)
            return (stabilized, (frame.forceRefresh && stabilized.isEmpty) ? .alreadyInTargetLanguage : .none)
        }

        // Update session-level dominant foreign source language memory once confirmed by clean multi-word
        // OR CJK text, and expose the active detected source language to the menu UI.
        if let resolvedSource {
            if lastDetectedSourceLanguage != resolvedSource {
                lastDetectedSourceLanguage = resolvedSource
                detectedLanguageHandler?(resolvedSource)
            }
            if resolvedSource != targetLang {
                let totalCleanWords = grouped.reduce(into: 0) { count, block in
                    count += block.text.split(whereSeparator: \.isWhitespace).count
                }
                let totalCJKScalars = grouped.reduce(into: 0) { count, block in
                    count += block.text.unicodeScalars.filter { RBTranslationTextGrouper.isCJKScalar($0) }.count
                }
                if totalCleanWords >= 3 || totalCJKScalars >= 4 {
                    if confirmedSessionSourceLanguage == resolvedSource {
                        confirmedSessionLanguageStreak = min(confirmedSessionLanguageStreak + 1, 10)
                    } else if confirmedSessionSourceLanguage == nil || totalCleanWords >= 5 || totalCJKScalars >= 6 {
                        confirmedSessionSourceLanguage = resolvedSource
                        confirmedSessionLanguageStreak = 1
                    }
                }
            }
        }

        let cacheSourceKey = resolvedSource ?? "auto"
        let allScreenSiblingTexts = grouped.map(\.text) + stillLockedEntries.map(\.block.sourceText)

        // 4. Contextual glossary + proper-noun preservation + scoped two-level cache lookup with read-time hygiene.
        //    - Standalone unknown ALL-CAPS proper-name banners ("FILLMORE", "HYRULE", "MIDGAR", "MARIO",
        //      "SAMUS", "YOSHI", "KIRBY", "PIKACHU") — including inside menus — are preserved verbatim.
        //    - Contextual roster names ("Link", "Fox" on character select) stay untouched while "link"/"fox"
        //      in ordinary dialogue sentences translate normally.
        //    - Standalone `<Honorific> <ALL-CAPS NAME>` ("Sir COO") translates only the honorific.
        //    - Legacy poisoned cache entries are surgically evicted via `cache.remove` without purging user data.
        let properNounProbes: [String?] = grouped.map { block in
            (block.segments.count == 1) ? block.text : nil
        }
        let unknownProperNounFlags: [Bool] = await MainActor.run {
            properNounProbes.map { probe in
                guard let probe else { return false }
                return RBTranslationVisionEngine.isUnknownAllCapsProperNounOnMain(
                    probe,
                    languageCode: resolvedSource
                )
            }
        }

        struct PendingTranslationItem {
            let id: String
            let sourceText: String
            let cacheSourceText: String
            let queryText: String
            let buttonTokens: [(placeholder: String, original: String)]
            let quality: Double
            let contextScope: String
            let severeTokens: [String]
            let allMisspelledTokens: [String]
        }

        var cachedTexts: [String: String] = [:]
        var uncachedItems: [PendingTranslationItem] = []
        var honorificSuffixes: [String: String] = [:]
        var hits = 0
        var misses = 0

        for (blockIdx, block) in grouped.enumerated() {
            let blockQuality = blockQualities[blockIdx]
            let severeTokens = blockSevereTokens[blockIdx]
            let allMisspelledTokens = blockIdx < blockAllMisspelledTokens.count ? blockAllMisspelledTokens[blockIdx] : severeTokens
            let isUnknownProperBanner = unknownProperNounFlags[blockIdx]
            if isUnknownProperBanner {
                let core = block.text.trimmingCharacters(in: CharacterSet(charactersIn: ".,!?;:'\"()[]{} "))
                if core.count >= 2 && core.count <= 10,
                   core.allSatisfy({ $0.isASCII && $0.isLetter && $0.isUppercase }),
                   sessionProtectedProperNames.count < 16
                {
                    if sessionProtectedProperNames.insert(core).inserted {
                        profileStore.recordConfirmedProperNouns(allCaps: [core], forGameScope: gameScopeKey)
                    }
                }
            }
            let wordCount = block.text.split(whereSeparator: \.isWhitespace).count
            let trimmedForUI = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let bodyWithoutFinalPunct = trimmedForUI.last.map({ ".!?。！？".contains($0) }) == true
                ? String(trimmedForUI.dropLast())
                : trimmedForUI
            let hasOnlyAllowedFinalUIPunct = !bodyWithoutFinalPunct.contains(where: { ".!?。！？".contains($0) })
                && (bodyWithoutFinalPunct == trimmedForUI || wordCount <= 2)
            let isShortStandaloneUI = (block.segments.count == 1 && wordCount <= 4 && hasOnlyAllowedFinalUIPunct)
            let glossaryContext = RBTranslationGlossary.Context(
                gameId: gameId,
                gameTitle: gameTitle,
                isMenuOrShortLabel: isShortStandaloneUI,
                screenSiblingTexts: allScreenSiblingTexts
            )

            if isShortStandaloneUI && RBTranslationGlossary.isStandaloneProtectedName(block.text, context: glossaryContext) {
                for (segIdx, segment) in block.segments.enumerated() {
                    let segText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !segText.isEmpty else { continue }
                    cachedTexts["g\(blockIdx)#\(segIdx)"] = segText
                }
                continue
            }

            for (segIdx, segment) in block.segments.enumerated() {
                let segText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !segText.isEmpty else { continue }
                let segID = "g\(blockIdx)#\(segIdx)"

                if isUnknownProperBanner || RBTranslationTextGrouper.isNonTranslatableStandaloneToken(segText) {
                    cachedTexts[segID] = segText
                    continue
                }

                if isShortStandaloneUI,
                   let glossaryHit = RBTranslationGlossary.lookupContextualUI(
                       text: segText,
                       sourceLanguage: resolvedSource,
                       targetLanguage: targetLang,
                       context: glossaryContext
                   )
                {
                    cachedTexts[segID] = glossaryHit
                    hits += 1
                    continue
                }
                if isShortStandaloneUI,
                   segText.split(whereSeparator: \.isWhitespace).count == 1
                {
                    let fuzzyHit = await MainActor.run {
                        RBTranslationVisionEngine.lookupFuzzyConfusableUIOnMain(
                            text: segText,
                            sourceLanguage: resolvedSource,
                            targetLanguage: targetLang,
                            context: glossaryContext
                        )
                    }
                    if let fuzzyHit {
                        cachedTexts[segID] = fuzzyHit
                        hits += 1
                        continue
                    }
                }

                let baseQueryText: String
                let isHonorificSplit: Bool
                if let split = RBTranslationTextGrouper.splitHonorificAndAllCapsName(segText) {
                    baseQueryText = RBTranslationTextGrouper.normalizeForTranslation(split.honorific)
                    honorificSuffixes[segID] = " \(split.name)\(split.trailingPunctuation)"
                    isHonorificSplit = true
                    if sessionProtectedProperNames.count < 16 {
                        if sessionProtectedProperNames.insert(split.name).inserted {
                            profileStore.recordConfirmedProperNouns(allCaps: [split.name], forGameScope: gameScopeKey)
                        }
                    }
                } else {
                    baseQueryText = RBTranslationTextGrouper.normalizeForTranslation(segText)
                    isHonorificSplit = false
                    var newlyLearnedInline: [String] = []
                    for inlineName in RBTranslationTextGrouper.extractInlineHonorificAllCapsNames(from: segText) {
                        if sessionProtectedProperNames.count < 16 {
                            if sessionProtectedProperNames.insert(inlineName).inserted {
                                newlyLearnedInline.append(inlineName)
                            }
                        }
                    }
                    if !newlyLearnedInline.isEmpty {
                        profileStore.recordConfirmedProperNouns(allCaps: newlyLearnedInline, forGameScope: gameScopeKey)
                    }
                }

                let segWords = segText.split(whereSeparator: \.isWhitespace).count
                // Isolate short/ambiguous UI labels by (gameScope, ui) so terms like "Stock" or "Link"
                // never collide across games or between menus and dialogues.
                let contextScope = (segWords <= 3 || block.menuGroupID != nil)
                    ? "\(gameScopeKey)|ui"
                    : ""

                if let hit = await cache.lookup(
                    sourceLanguage: cacheSourceKey,
                    targetLanguage: targetLang,
                    text: baseQueryText,
                    contextScope: contextScope
                ) {
                    if RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                        source: segText,
                        translated: hit,
                        severeSourceTokens: severeTokens,
                        minorSourceTokens: allMisspelledTokens,
                        sourceLanguage: resolvedSource,
                        targetLanguage: targetLang
                    ) {
                        cachedTexts[segID] = hit
                        hits += 1
                        continue
                    } else {
                        // Surgically evict stale/poisoned cached entry without touching valid user data.
                        await cache.remove(
                            sourceLanguage: cacheSourceKey,
                            targetLanguage: targetLang,
                            text: baseQueryText,
                            contextScope: contextScope
                        )
                    }
                }

                if let carried = lookupConfirmedRecentSentence(
                    queryText: baseQueryText,
                    candidateQuality: blockQuality
                ), RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                    source: segText,
                    translated: carried,
                    severeSourceTokens: severeTokens,
                    minorSourceTokens: allMisspelledTokens,
                    sourceLanguage: resolvedSource,
                    targetLanguage: targetLang
                ) {
                    // Reuse confirmed translation when a scrolled RPG dialogue line carries over
                    // from the previous page with minor 1-char OCR noise (eliminates drift/typos).
                    cachedTexts[segID] = carried
                    hits += 1
                } else {
                    var protected = isHonorificSplit
                        ? (query: baseQueryText, tokens: [(placeholder: String, original: String)]())
                        : RBTranslationTextGrouper.protectButtonPromptsForTranslation(
                            baseQueryText,
                            sourceLanguage: resolvedSource,
                            targetLanguage: targetLang
                        )
                    if !isHonorificSplit && !sessionProtectedProperNames.isEmpty {
                        protected = RBTranslationTextGrouper.protectSessionProperNames(
                            protected.query,
                            protectedNames: sessionProtectedProperNames,
                            existingTokens: protected.tokens
                        )
                    }
                    uncachedItems.append(
                        PendingTranslationItem(
                            id: segID,
                            sourceText: segText,
                            cacheSourceText: baseQueryText,
                            queryText: protected.query,
                            buttonTokens: protected.tokens,
                            quality: blockQuality,
                            contextScope: contextScope,
                            severeTokens: severeTokens,
                            allMisspelledTokens: allMisspelledTokens
                        )
                    )
                    misses += 1
                }
            }
        }

        // 5. Batched Apple Translation for cache misses only (strictly .installed pairs — never pops up
        //    system download prompts in mid-game). Strictly validate translated output BEFORE calling
        //    `cache.store` and `rememberConfirmedSentence` so corrupted outputs are NEVER cached or shown!
        var freshlyTranslated: [String: String] = [:]
        var translationElapsedMs: Double?
        var notice: RBTranslationPipelineNotice = .none

        if !uncachedItems.isEmpty {
            let trStart = CFAbsoluteTimeGetCurrent()
            let requestPayload = uncachedItems.map { (id: $0.id, text: $0.queryText) }
            do {
                let rawTranslated = try await translator.translateBatch(
                    requestPayload,
                    sourceLanguage: resolvedSource,
                    targetLanguage: targetLang
                )
                translationElapsedMs = (CFAbsoluteTimeGetCurrent() - trStart) * 1000.0
                for item in uncachedItems {
                    guard let translated = rawTranslated[item.id] else { continue }
                    let flattened = translated
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let cleaned = RBTranslationTextGrouper.restoreProtectedButtonTokens(
                        in: flattened,
                        tokens: item.buttonTokens,
                        targetLanguage: targetLang
                    )
                    // Final post-translation trustworthiness gate BEFORE display AND BEFORE cache.store!
                    guard RBTranslationVisionEngine.isTranslationOutputTrustworthy(
                        source: item.sourceText,
                        translated: cleaned,
                        severeSourceTokens: item.severeTokens,
                        minorSourceTokens: item.allMisspelledTokens,
                        sourceLanguage: resolvedSource,
                        targetLanguage: targetLang
                    ) else {
                        groupDiag.rejectedLowQuality += 1
                        continue
                    }
                    freshlyTranslated[item.id] = cleaned
                    if item.quality >= 0.74 {
                        await cache.store(
                            sourceLanguage: cacheSourceKey,
                            targetLanguage: targetLang,
                            sourceText: item.cacheSourceText,
                            translatedText: cleaned,
                            contextScope: item.contextScope
                        )
                        rememberConfirmedSentence(
                            sourceText: item.cacheSourceText,
                            translatedText: cleaned,
                            quality: item.quality
                        )
                    }
                }
            } catch let RBTranslationEngineError.modelNotInstalled(missingSrc, missingDst) {
                translationElapsedMs = (CFAbsoluteTimeGetCurrent() - trStart) * 1000.0
                notice = .modelNotInstalled(source: missingSrc, target: missingDst)
            } catch {
                translationElapsedMs = (CFAbsoluteTimeGetCurrent() - trStart) * 1000.0
            }
        }

        // 6. Reassemble structured translated blocks (preserving exact markers and `\n` / `\n\n` breaks).
        //    First pass collects all assembled outputs so aligned sibling items of a translated menu group
        //    (e.g. `Beginner` -> `Débutant` alongside French cognates `Normal` and `Expert`) render uniformly!
        struct AssembledCandidate {
            let block: RBGroupedTextBlock
            let translatedText: String
            let allFromCache: Bool
            let quality: Double
            let effectivelyUntranslated: Bool
            let hasCleanSpelling: Bool
            let isUnknownProperNoun: Bool
        }

        var assembledList: [AssembledCandidate] = []
        assembledList.reserveCapacity(grouped.count)
        var translatedMenuGroups = Set<String>()

        for (blockIdx, block) in grouped.enumerated() {
            var segSources: [String] = []
            var segBodies: [String] = []
            var segMeta: [(marker: String, separator: String)] = []
            segSources.reserveCapacity(block.segments.count)
            segBodies.reserveCapacity(block.segments.count)
            segMeta.reserveCapacity(block.segments.count)
            var allFromCache = true
            var translatedSegmentCount = 0

            for (segIdx, segment) in block.segments.enumerated() {
                let segText = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !segText.isEmpty else { continue }
                let segID = "g\(blockIdx)#\(segIdx)"
                let rawTranslated: String
                if let cached = cachedTexts[segID] {
                    rawTranslated = cached
                } else if let fresh = freshlyTranslated[segID] {
                    rawTranslated = fresh
                    allFromCache = false
                } else {
                    translatedSegmentCount = 0
                    break
                }
                translatedSegmentCount += 1
                let cleaned = rawTranslated
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var segmentBody = cleaned.isEmpty ? segText : cleaned
                if let suffix = honorificSuffixes[segID] {
                    segmentBody += suffix
                }
                segmentBody = RBTranslationTextGrouper.polishTranslatedTypography(
                    source: segText,
                    translated: segmentBody,
                    targetLanguage: targetLang
                )
                segSources.append(segText)
                segBodies.append(segmentBody)
                segMeta.append((marker: segment.leadingMarker, separator: segment.trailingSeparator))
            }

            guard translatedSegmentCount > 0 else { continue }
            let harmonizedBodies = RBTranslationTextGrouper.harmonizeDialogueBlockRegister(
                sourceSegments: segSources,
                translatedSegments: segBodies,
                targetLanguage: targetLang
            )
            let translatedText = zip(harmonizedBodies, segMeta)
                .map { body, meta in meta.marker + body + meta.separator }
                .joined()
                .trimmingCharacters(in: .newlines)
            guard !translatedText.isEmpty else { continue }

            let unchanged = RBTranslationTextGrouper.isEffectivelyUntranslated(
                source: block.text,
                translated: translatedText
            )
            if !unchanged, let groupID = block.menuGroupID {
                translatedMenuGroups.insert(groupID)
            }
            let blockDiag = blockIdx < blockSpellDiags.count ? blockSpellDiags[blockIdx] : .clean
            let isCleanSpelling = blockDiag.misspelledWords == 0 && !blockDiag.hasSevereCorruption
            assembledList.append(
                AssembledCandidate(
                    block: block,
                    translatedText: translatedText,
                    allFromCache: allFromCache,
                    quality: blockQualities[blockIdx],
                    effectivelyUntranslated: unchanged,
                    hasCleanSpelling: isCleanSpelling,
                    isUnknownProperNoun: unknownProperNounFlags[blockIdx]
                )
            )
        }

        var translatedBlocks: [RBTranslatedTextBlock] = stillLockedEntries.map(\.block)
        translatedBlocks.reserveCapacity(stillLockedEntries.count + assembledList.count)

        for item in assembledList {
            // Skip standalone unchanged proper nouns / acronyms (e.g. "FILLMORE", "Tanzra", "DK", "Samus"),
            // while keeping cognate sibling items strictly inside a translated VERTICAL menu list
            // ("Débutant" / "Normal" / "Expert") — NEVER forcing redundant dark boxes onto unchanged
            // horizontal cells (`_hmenu_`) or onto noisy/unknown tokens (`Naz`, `Super-`, `, Oros`)!
            if item.effectivelyUntranslated {
                let trimmedItem = item.block.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let eligibleUntranslatedMenuSibling = item.hasCleanSpelling
                    && !item.isUnknownProperNoun
                    && trimmedItem.count >= 4
                    && !trimmedItem.hasSuffix("-")
                    && !RBTranslationVisionEngine.hasLeadingStrayPunctuationPhrase(trimmedItem)
                guard eligibleUntranslatedMenuSibling else { continue }
                let inActiveVerticalTranslatedMenu = item.block.menuGroupID.map {
                    $0.contains("_vmenu_") && translatedMenuGroups.contains($0)
                } ?? false
                let alignsWithLockedVerticalMenuSibling = stillLockedEntries.contains { locked in
                    guard locked.block.screenIndex == item.block.screenIndex,
                          let lockedGroup = locked.block.menuGroupID,
                          lockedGroup.contains("_vmenu_")
                    else { return false }
                    let lb = locked.block.overlayNormalizedBox
                    let cb = item.block.overlayNormalizedBox
                    let alignedX = abs(lb.midX - cb.midX) <= 0.065 || abs(lb.minX - cb.minX) <= 0.055
                    let nearbyY = abs(lb.midY - cb.midY) <= 0.24
                    return alignedX && nearbyY
                }
                if !inActiveVerticalTranslatedMenu && !alignsWithLockedVerticalMenuSibling {
                    continue
                }
            }
            let block = item.block
            translatedBlocks.append(
                RBTranslatedTextBlock(
                    stableID: block.id,
                    sourceText: block.text,
                    translatedText: item.translatedText,
                    targetLanguage: targetLang,
                    isRightToLeft: targetIsRTL,
                    overlayNormalizedBox: block.overlayNormalizedBox,
                    screenIndex: block.screenIndex,
                    screenOutputRect: block.screenOutputRect,
                    lineCount: block.lineCount,
                    fromCache: item.allFromCache,
                    confidence: block.averageConfidence,
                    sourceNormalizedBox: block.sourceNormalizedBox,
                    textAlignment: block.textAlignment,
                    qualityScore: item.quality,
                    menuGroupID: block.menuGroupID
                )
            )
        }

        let reconciledBaseBlocks: [RBTranslatedTextBlock]
        if !wasMajorSceneCut, let signature, !softlyReplacedLockedEntries.isEmpty {
            var restored = translatedBlocks
            for softLocked in softlyReplacedLockedEntries {
                let coveredByNewBlock = restored.contains { candidate in
                    candidate.screenIndex == softLocked.block.screenIndex
                        && RBTranslationStabilizer.overlapRatio(
                            candidate.overlayNormalizedBox,
                            softLocked.block.overlayNormalizedBox
                        ) >= 0.20
                }
                guard !coveredByNewBlock else { continue }
                let rc = RBTranslationChangeDetector.measureROIChange(
                    previous: softLocked.lockedSignature,
                    current: signature,
                    normalizedBox: softLocked.block.sourceNormalizedBox
                )
                let luma = RBTranslationChangeDetector.roiLumaRange(
                    in: signature,
                    normalizedBox: softLocked.block.sourceNormalizedBox
                )
                if (rc.isIsolatedBottomIndicatorBlink || rc.meanDiff < 4.5)
                    && (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65
                {
                    restored.append(softLocked.block)
                    stillLockedEntries.append(softLocked)
                }
            }
            reconciledBaseBlocks = restored
        } else {
            reconciledBaseBlocks = translatedBlocks
        }

        let reconciled = reconcilePreservedHighlightEntries(
            baseBlocks: reconciledBaseBlocks,
            preserved: highlightPreservedForThisPass,
            stillLocked: stillLockedEntries,
            rawGrouped: rawGrouped,
            signature: signature,
            previousCommittedSignature: previousCommittedSignature,
            wasMajorSceneCut: wasMajorSceneCut
        )
        let shouldReplaceProvisional = !capturedWhileStillMoving && lastPassWasProvisional
        let stabilized = stabilizer.update(
            with: reconciled.blocks,
            clearImmediatelyOnEmpty: clearImmediatelyOnEmpty,
            forceReplace: frame.forceRefresh,
            replaceProvisional: shouldReplaceProvisional
        )
        hasVisibleOverlayBlocks = !stabilized.isEmpty
        if !grouped.isEmpty {
            consecutiveEmptyOutsideScans = 0
        }
        if stabilizer.lastStableTranslationChanges > 0 {
            metrics.recordRegionDiagnostics(stableTranslationChanges: stabilizer.lastStableTranslationChanges)
        }

        finalizeVacatedRetryTracking(
            stabilized: stabilized,
            activeVacatedROI: activeVacatedROIForThisPass,
            capturedWhileStillMoving: capturedWhileStillMoving
        )

        lastActiveROIs = stabilized.map(\.sourceNormalizedBox)
        if !stabilized.isEmpty {
            consecutiveEmptyGameplayPasses = 0
            staticRejectedRetryRemaining = 0
            pendingStaticRetryROI = nil
        } else if !capturedWhileStillMoving && !uncachedItems.isEmpty && freshlyTranslated.isEmpty && notice == .none && staticRetryCountForCurrentScene < 2 {
            staticRetryCountForCurrentScene += 1
            staticRejectedRetryRemaining = 1
            pendingStaticRetryROI = nil
        }
        if let signature, !capturedWhileStillMoving {
            var priorLockedByID = Dictionary(
                uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.lockedSignature) }
            )
            let priorPanelByID = Dictionary(
                uniqueKeysWithValues: stillLockedEntries.map { ($0.block.stableID, $0.panelKind) }
            )
            for (id, sig) in reconciled.signatureOverrides {
                priorLockedByID[id] = sig
            }
            lockedEntries = stabilized.map { block in
                let lockedSig = priorLockedByID[block.stableID] ?? signature
                let panelKind = priorPanelByID[block.stableID]
                    ?? resolvePanelKind(in: lockedSig, normalizedBox: block.sourceNormalizedBox)
                if priorPanelByID[block.stableID] == nil,
                   panelKind != .unknown,
                   block.menuGroupID == nil,
                   (block.lineCount >= 2 || block.sourceNormalizedBox.width >= 0.22)
                {
                    let updatedDominant = profileStore.recordObservedPanelKind(panelKind, forGameScope: gameScopeKey)
                    if updatedDominant != .unknown {
                        learnedPanelKind = updatedDominant
                    }
                }
                return LockedBlockEntry(
                    block: block,
                    lockedSignature: lockedSig,
                    panelKind: panelKind
                )
            }
            lastPassWasProvisional = false
        } else {
            lockedEntries = stillLockedEntries
            lastPassWasProvisional = capturedWhileStillMoving
        }

        let e2eMs = (ProcessInfo.processInfo.systemUptime - frame.capturedAtUptime) * 1000.0
        metrics.recordPipelinePass(
            ocrMs: totalOCRMs,
            translationMs: translationElapsedMs,
            endToEndMs: e2eMs,
            hits: hits,
            misses: misses
        )
        cadenceHintHandler?(capturedWhileStillMoving, 0)

        if stabilized.isEmpty && notice == .none && frame.forceRefresh {
            notice = .alreadyInTargetLanguage
        }
        return (stabilized, notice)
    }

    /// Isolates strictly clean segments of a multi-segment dialogue block when one sentence is cleanly
    /// readable and another sentence remains OCR-corrupted after Pass 2 (e.g. ActRaiser `"Press B Button
    /// to enter any letter you select."` + corrupted `"Press goosencefitten letter entry."`).
    /// Never invents missing text; returns `nil` if no clean segment can be geometrically isolated.
    public static func isolateCleanSegments(
        in block: RBGroupedTextBlock,
        segmentDiagnostics: [RBTranslationVisionEngine.SpellDiagnostics],
        matchingScreen: RBTranslationScreenRegion? = nil
    ) -> RBGroupedTextBlock? {
        guard block.segments.count >= 2, block.segments.count == segmentDiagnostics.count else {
            return nil
        }
        var kept: [RBStructuredTextSegment] = []
        var unionScreenBox = CGRect.null
        for (seg, diag) in zip(block.segments, segmentDiagnostics) {
            let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !diag.hasSevereCorruption, diag.score >= 0.65 else {
                continue
            }
            let structScore = RBTranslationVisionEngine.structuralOCRQualityScore(
                text: trimmed,
                confidence: block.averageConfidence
            )
            guard structScore >= 0.58 else { continue }
            guard let segBox = seg.screenNormalizedBox else {
                // Without exact per-segment bounds, we cannot avoid covering the corrupted portion.
                return nil
            }
            kept.append(
                RBStructuredTextSegment(
                    leadingMarker: seg.leadingMarker,
                    text: trimmed,
                    trailingSeparator: "",
                    screenNormalizedBox: segBox
                )
            )
            unionScreenBox = unionScreenBox.isNull ? segBox : unionScreenBox.union(segBox)
        }
        guard !kept.isEmpty, kept.count < block.segments.count, !unionScreenBox.isNull else {
            return nil
        }
        // Re-join kept segments with `\n` only between kept items (no trailing newline).
        let finalSegments = kept.enumerated().map { idx, seg in
            RBStructuredTextSegment(
                leadingMarker: seg.leadingMarker,
                text: seg.text,
                trailingSeparator: (idx < kept.count - 1) ? "\n" : "",
                screenNormalizedBox: seg.screenNormalizedBox
            )
        }
        let combinedText = finalSegments.map { $0.leadingMarker + $0.text + $0.trailingSeparator }.joined()
        if block.lineCount >= 3 && block.text.count >= 45 {
            let keptWords = combinedText.split(whereSeparator: \.isWhitespace).count
            if combinedText.count * 100 < block.text.count * 35 && keptWords <= 4 {
                return nil
            }
        }
        let outRect = matchingScreen?.outputRect ?? block.screenOutputRect
        let srcRect = matchingScreen?.sourceRect ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let overlayBox = RBTranslationTextGrouper.mapScreenBoxToOverlay(screenBox: unionScreenBox, screenOutputRect: outRect)
        let sourceBox = RBTranslationTextGrouper.mapScreenBoxToOverlay(screenBox: unionScreenBox, screenOutputRect: srcRect)
        let quality = RBTranslationVisionEngine.structuralOCRQualityScore(
            text: combinedText,
            confidence: block.averageConfidence
        )
        return RBGroupedTextBlock(
            id: block.id,
            text: combinedText,
            averageConfidence: block.averageConfidence,
            screenNormalizedBox: unionScreenBox,
            overlayNormalizedBox: overlayBox,
            screenIndex: block.screenIndex,
            screenOutputRect: outRect,
            lineCount: max(1, kept.count),
            sourceNormalizedBox: sourceBox,
            segments: finalSegments,
            textAlignment: block.textAlignment,
            qualityScore: quality,
            menuGroupID: block.menuGroupID
        )
    }

    private func finalizeVacatedRetryTracking(
        stabilized: [RBTranslatedTextBlock],
        activeVacatedROI: CGRect?,
        capturedWhileStillMoving: Bool
    ) {
        guard let vacatedROI = activeVacatedROI else { return }
        let hasVisibleInVacated = stabilized.contains { block in
            RBTranslationStabilizer.overlapRatio(block.sourceNormalizedBox, vacatedROI) >= 0.15
        }
        if hasVisibleInVacated {
            pendingVacatedRetryROI = nil
            vacatedRetryRemaining = 0
            vacatedNeedsEnhancedRetry = false
        } else if !capturedWhileStillMoving && pendingVacatedRetryROI != nil && vacatedRetryRemaining > 0 {
            // Pass 1 produced no visible translation inside the vacated area (e.g. only cognates read
            // while the translatable sibling was missed): schedule 1 bounded enhanced ROI pass next tick.
            vacatedNeedsEnhancedRetry = true
        }
    }

    private func rememberConfirmedSentence(sourceText: String, translatedText: String, quality: Double) {
        guard quality >= 0.80 else { return }
        let normalized = RBTranslationCache.normalizeTextForKey(sourceText).lowercased()
        let wordCount = normalized.split(whereSeparator: \.isWhitespace).count
        guard wordCount >= 3, normalized.count >= 14 else { return }
        if let existingIdx = recentConfirmedSentences.firstIndex(where: { $0.normalizedSource == normalized }) {
            recentConfirmedSentences.remove(at: existingIdx)
        }
        recentConfirmedSentences.append(
            ConfirmedSentenceMemory(
                normalizedSource: normalized,
                translatedText: translatedText,
                qualityScore: quality
            )
        )
        if recentConfirmedSentences.count > 12 {
            recentConfirmedSentences.removeFirst(recentConfirmedSentences.count - 12)
        }
    }

    private func lookupConfirmedRecentSentence(queryText: String, candidateQuality: Double) -> String? {
        guard !recentConfirmedSentences.isEmpty, candidateQuality < 0.84 else { return nil }
        let normalized = RBTranslationCache.normalizeTextForKey(queryText).lowercased()
        let wordCount = normalized.split(whereSeparator: \.isWhitespace).count
        guard wordCount >= 3, normalized.count >= 14 else { return nil }
        var bestMatch: ConfirmedSentenceMemory?
        var bestSim = 0.0
        for item in recentConfirmedSentences {
            if RBTranslationStabilizer.isScrolledOrDifferentDialogue(
                previous: item.normalizedSource,
                candidate: normalized
            ) {
                continue
            }
            let sim = RBTranslationStabilizer.textSimilarity(normalized, item.normalizedSource)
            if sim >= 0.86 && sim > bestSim && item.qualityScore >= candidateQuality + 0.05 {
                bestSim = sim
                bestMatch = item
            }
        }
        return bestMatch?.translatedText
    }

    /// Preserves Vision `.accurate` OCR + language correction under `.serious` thermal pressure
    /// (where cadence throttling already caps power) so bitmap/3D fonts never collapse into
    /// garbled `.fast` reads; only drops to `.fast` under `.critical`.
    public static func shouldUseFastOCR(
        thermalState: ProcessInfo.ThermalState,
        forceRefresh: Bool
    ) -> Bool {
        !forceRefresh && thermalState == .critical
    }

    private func reconcilePreservedHighlightEntries(
        baseBlocks: [RBTranslatedTextBlock],
        preserved: [LockedBlockEntry],
        stillLocked: [LockedBlockEntry],
        rawGrouped: [RBGroupedTextBlock],
        signature: RBTranslationChangeDetector.Signature?,
        previousCommittedSignature: RBTranslationChangeDetector.Signature?,
        wasMajorSceneCut: Bool
    ) -> (blocks: [RBTranslatedTextBlock], signatureOverrides: [String: RBTranslationChangeDetector.Signature]) {
        guard !preserved.isEmpty, !wasMajorSceneCut, let sig = signature else {
            return (baseBlocks, [:])
        }
        if let prevSig = previousCommittedSignature,
           RBTranslationChangeDetector.hasDarkToDarkLayoutShift(previous: prevSig, current: sig)
        {
            return (baseBlocks, [:])
        }

        var result = baseBlocks
        var overrides: [String: RBTranslationChangeDetector.Signature] = [:]
        let hasMatchedScreenSibling = !stillLocked.isEmpty || !baseBlocks.isEmpty

        for item in preserved {
            guard !RBTranslationChangeDetector.hasDarkToDarkLayoutShift(
                previous: item.lockedSignature,
                current: sig
            ) else {
                continue
            }
            if !hasMatchedScreenSibling {
                let itemGlobalDiff = RBTranslationChangeDetector.meanAbsoluteDiff(
                    previous: item.lockedSignature,
                    current: sig
                )
                guard itemGlobalDiff < 8.5 else { continue }
            }
            let luma = RBTranslationChangeDetector.roiLumaRange(
                in: sig,
                normalizedBox: item.block.sourceNormalizedBox
            )
            guard (Int(luma.maxPeak) - Int(luma.minLuma)) >= 65 else {
                continue
            }
            let alreadyPresentInResult = result.contains {
                $0.screenIndex == item.block.screenIndex
                    && RBTranslationStabilizer.overlapRatio($0.overlayNormalizedBox, item.block.overlayNormalizedBox) >= 0.22
            }
            if alreadyPresentInResult {
                continue
            }
            let itemNorm = RBTranslationCache.normalizeTextForKey(item.block.sourceText).lowercased()
            let replacedByDifferentText = rawGrouped.contains { cand in
                guard cand.screenIndex == item.block.screenIndex,
                      cand.qualityScore >= 0.68,
                      !RBTranslationTextGrouper.isLikelyOCRGibberish(cand.text),
                      RBTranslationStabilizer.overlapRatio(cand.overlayNormalizedBox, item.block.overlayNormalizedBox) >= 0.25
                else {
                    return false
                }
                let candNorm = RBTranslationCache.normalizeTextForKey(cand.text).lowercased()
                return RBTranslationStabilizer.textSimilarity(itemNorm, candNorm) < 0.65
            }
            guard !replacedByDifferentText else { continue }
            result.append(item.block)
            overrides[item.block.stableID] = sig
        }
        return (result, overrides)
    }

    /// Filters out blocks from a finished in-flight frame whose source ROI has ALREADY closed or
    /// been replaced in a newer `pendingFrame` captured while OCR/Apple Translation was running,
    /// so dismissed/scrolled RPG dialogues never flash onto the screen as stale ghosts.
    private func filterBlocksStillFresh(
        _ blocks: [RBTranslatedTextBlock],
        against newerFrame: RBTranslationCapturedFrame
    ) -> [RBTranslatedTextBlock] {
        guard !blocks.isEmpty, let committedSig = lastCommittedSignature else {
            return blocks
        }
        let newerSig: RBTranslationChangeDetector.Signature?
        switch newerFrame.payload {
        case let .pixelBuffer(pb):
            newerSig = changeDetector.signature(from: pb, verticallyFlipped: newerFrame.verticallyFlipped)
        case let .cgImage(img):
            newerSig = changeDetector.signature(from: img, verticallyFlipped: newerFrame.verticallyFlipped)
        }
        guard let newerSig else { return blocks }
        if newerSig.isUniformDark
            || newerSig.isLowContrastTransition
            || RBTranslationChangeDetector.hasMajorSceneShift(previous: committedSig, current: newerSig)
        {
            return []
        }
        return blocks.filter { block in
            let luma = RBTranslationChangeDetector.roiLumaRange(
                in: newerSig,
                normalizedBox: block.sourceNormalizedBox
            )
            if (Int(luma.maxPeak) - Int(luma.minLuma)) < 55 {
                return false
            }
            let panelKind = resolvePanelKind(in: committedSig, normalizedBox: block.sourceNormalizedBox)
            let policy = RBTranslationPanelPolicy.policy(for: panelKind)
            if policy.useDarkInkStability {
                return !RBTranslationChangeDetector.hasDarkInkChanged(
                    previous: committedSig,
                    current: newerSig,
                    normalizedBox: block.sourceNormalizedBox,
                    policy: policy
                )
            }
            let rc = RBTranslationChangeDetector.measureROIChange(
                previous: committedSig,
                current: newerSig,
                normalizedBox: block.sourceNormalizedBox
            )
            if rc.isIsolatedBottomIndicatorBlink {
                return true
            }
            if rc.meanDiff >= policy.filterFreshMeanDiff {
                return false
            }
            if rc.sampleCount >= 8, Double(rc.changedCells) / Double(rc.sampleCount) >= policy.filterFreshChangedFraction {
                return false
            }
            return true
        }
    }

    private func drainLoop(startingWith first: RBTranslationCapturedFrame) async {
        var current: RBTranslationCapturedFrame? = first
        while let frame = current {
            if let outcome = await processSingleFrameDetailed(frame) {
                let settingsSnapshot = currentSettings
                var blocksToPublish = outcome.blocks
                if !frame.forceRefresh, !blocksToPublish.isEmpty, let queuedNext = pendingFrame {
                    let fresh = filterBlocksStillFresh(blocksToPublish, against: queuedNext)
                    if fresh.count != blocksToPublish.count {
                        blocksToPublish = fresh
                        let freshIDs = Set(fresh.map(\.stableID))
                        lockedEntries.removeAll { !freshIDs.contains($0.block.stableID) }
                        lastActiveROIs = fresh.map(\.sourceNormalizedBox)
                        _ = stabilizer.update(with: fresh, clearImmediatelyOnEmpty: true, forceReplace: true)
                        hasVisibleOverlayBlocks = !fresh.isEmpty
                    }
                }
                resultHandler?(blocksToPublish, settingsSnapshot, outcome.notice, frame.forceRefresh)
            }
            current = pendingFrame
            pendingFrame = nil
        }
        isProcessing = false
    }
}

/// Lock-free-fast atomic gate inspected by render/emulation threads before touching any GPU/UI work.
private final class RBTranslationAtomicGate: Sendable {
    private struct State: Sendable {
        var enabled: Bool = false
        var paused: Bool = false
        var invalidated: Bool = false
        var continuousMode: Bool = true
        var pendingManualTrigger: Bool = false
        var nextAllowedUptime: TimeInterval = 0
        var minIntervalSeconds: TimeInterval = 0.45
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func configure(enabled: Bool, continuousMode: Bool, paused: Bool, minIntervalSeconds: TimeInterval) {
        state.withLock { s in
            s.enabled = enabled
            s.continuousMode = continuousMode
            s.paused = paused
            s.minIntervalSeconds = max(0.10, minIntervalSeconds)
        }
    }

    func requestManualTrigger() {
        state.withLock { s in
            guard s.enabled, !s.invalidated else { return }
            s.paused = false
            s.pendingManualTrigger = true
            s.nextAllowedUptime = 0
        }
    }

    func hasPendingManualTrigger() -> Bool {
        state.withLock { $0.pendingManualTrigger }
    }

    func invalidate() {
        state.withLock { s in
            s.enabled = false
            s.invalidated = true
            s.pendingManualTrigger = false
        }
    }

    /// Ultra-fast read-only check suitable for calling on every emulation frame (sub-microsecond when off).
    func wantsFrameNow() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return state.withLock { s in
            guard s.enabled, !s.paused, !s.invalidated else { return false }
            if s.pendingManualTrigger { return true }
            guard s.continuousMode else { return false }
            return now >= s.nextAllowedUptime
        }
    }

    /// Claims the capture slot atomically and returns whether this capture is a forced manual trigger.
    func claimCaptureSlot() -> (claimed: Bool, forceRefresh: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        return state.withLock { s in
            guard s.enabled, !s.paused, !s.invalidated else { return (false, false) }
            if s.pendingManualTrigger {
                s.pendingManualTrigger = false
                s.nextAllowedUptime = now + s.minIntervalSeconds
                return (true, true)
            }
            guard s.continuousMode, now >= s.nextAllowedUptime else { return (false, false) }
            s.nextAllowedUptime = now + s.minIntervalSeconds
            return (true, false)
        }
    }
}

/// Weak holder tracking `CAMetalLayer.framebufferOnly` overrides so disabling or invalidating
/// translation restores the exact original value with zero residual overhead.
@MainActor
private final class RBTrackedMetalLayer {
    weak var layer: CAMetalLayer?
    let originalFramebufferOnly: Bool

    init(layer: CAMetalLayer, originalFramebufferOnly: Bool) {
        self.layer = layer
        self.originalFramebufferOnly = originalFramebufferOnly
    }
}

/// Central universal real-time translation session shared by every RewindBox engine bridge.
@objc(RBTranslationSwiftSession)
public final class RBTranslationSwiftSession: NSObject, @unchecked Sendable {
    private let engineId: String
    private let gameId: String?
    private let gameTitle: String?
    private let uiLocale: String
    private let store: RBTranslationSettingsStore
    private let translator: any RBTextTranslating
    private let metrics: RBTranslationMetricsJournal
    private let metalCapture = RBTranslationMetalCapture(minDimension: 768, maxDimension: 1024)
    private let gate = RBTranslationAtomicGate()
    private let worker: RBTranslationPipelineWorker

    // MainActor-owned UI & scheduling state.
    @MainActor private weak var overlayContainer: UIView?
    @MainActor private var overlayView: RBTranslationOverlayView?
    @MainActor private var quickButton: RBTranslationQuickTriggerButton?
    @MainActor private var renderViewProvider: (() -> UIView?)?
    @MainActor private var screenDescriptorsProvider: (() -> [RBTranslationScreenRegion])?
    @MainActor private var pollTimer: Timer?
    @MainActor private var currentPollInterval: TimeInterval = 0
    @MainActor private var hasActiveOverlayBlocks: Bool = false
    @MainActor private var settings: RBTranslationSettings
    @MainActor private static var activeIdleTimerLeases: Int = 0
    @MainActor private var holdsIdleTimerLease: Bool = false
    @MainActor private var isPaused: Bool = false
    @MainActor private var isInvalidated: Bool = false
    @MainActor private var receivedDirectMetalFrames: Bool = false
    @MainActor private var observers: [NSObjectProtocol] = []
    @MainActor private var trackedMetalLayers: [RBTrackedMetalLayer] = []
    @MainActor private var lastModelNoticeKey: String?
    @MainActor private var lastModelNoticeUptime: TimeInterval = 0
    @MainActor private var detectedSourceLanguage: String?
    @MainActor private var missingModelPair: (source: String, target: String)?
    @MainActor private var manualFallbackWork: DispatchWorkItem?
    @MainActor private var manualRetryWork: DispatchWorkItem?

    @MainActor
    public init(
        engineId: String,
        gameId: String?,
        gameTitle: String?,
        locale: String?,
        overlayContainer: UIView,
        renderViewProvider: (() -> UIView?)?,
        screenDescriptorsProvider: (() -> [RBTranslationScreenRegion])?,
        store: RBTranslationSettingsStore = .shared,
        translator: any RBTextTranslating = RBTranslationAppleEngine.shared
    ) {
        let resolvedLocale = RBTranslationLocale.normalizedAppLocale(locale ?? store.appLocale)
        let resolvedGameId = RBTranslationSettingsStore.canonicalGameKey(gameId)
            ?? RBTranslationSettingsStore.canonicalGameKey(gameTitle)
        let initialSettings = store.settings(forGameId: resolvedGameId)
        let metricsJournal = RBTranslationMetricsJournal(engineId: engineId)

        self.engineId = engineId
        self.gameId = resolvedGameId
        self.gameTitle = gameTitle
        self.uiLocale = resolvedLocale
        self.store = store
        self.translator = translator
        self.metrics = metricsJournal
        self.overlayContainer = overlayContainer
        self.renderViewProvider = renderViewProvider
        self.screenDescriptorsProvider = screenDescriptorsProvider
        self.settings = initialSettings
        self.worker = RBTranslationPipelineWorker(
            settings: initialSettings,
            translator: translator,
            cache: .shared,
            metrics: metricsJournal,
            gameId: resolvedGameId,
            gameTitle: gameTitle
        )
        super.init()

        installLifecycleObservers()
        acquireIdleTimerLease()
        Task { [weak self, worker] in
            await worker.setResultHandler { [weak self] blocks, snapshotSettings, notice, wasManual in
                Task { @MainActor [weak self] in
                    self?.applyPipelineResult(
                        blocks: blocks,
                        settings: snapshotSettings,
                        notice: notice,
                        wasManual: wasManual
                    )
                }
            }
            await worker.setCadenceHintHandler { [weak self] awaitingSettle, unchangedStreak in
                Task { @MainActor [weak self] in
                    self?.applyAdaptiveCadenceHint(
                        awaitingSettle: awaitingSettle,
                        unchangedStreak: unchangedStreak
                    )
                }
            }
            await worker.setDetectedLanguageHandler { [weak self] detectedLang in
                Task { @MainActor [weak self] in
                    self?.detectedSourceLanguage = detectedLang
                }
            }
        }
        applySettingsOnMain(initialSettings)
    }

    @MainActor
    @objc(attachWithEngineId:gameId:gameTitle:locale:overlayContainer:renderViewProvider:packedScreensProvider:)
    public static func attachObjC(
        engineId: String,
        gameId: String?,
        gameTitle: String?,
        locale: String?,
        overlayContainer: UIView,
        renderViewProvider: (() -> UIView?)?,
        packedScreensProvider: (() -> [[NSNumber]])?
    ) -> RBTranslationSwiftSession {
        let regionsProvider: (() -> [RBTranslationScreenRegion])? = packedScreensProvider.map { provider in
            { Self.unpackScreens(provider()) }
        }
        return RBTranslationSwiftSession(
            engineId: engineId,
            gameId: gameId,
            gameTitle: gameTitle,
            locale: locale,
            overlayContainer: overlayContainer,
            renderViewProvider: renderViewProvider,
            screenDescriptorsProvider: regionsProvider
        )
    }

    @objc(submitMetalTexture:verticallyFlipped:packedScreens:)
    public func submitMetalTextureObjC(
        _ texture: any MTLTexture,
        verticallyFlipped: Bool,
        packedScreens: [[NSNumber]]?
    ) {
        let screens = packedScreens.map(Self.unpackScreens)
        submitMetalTexture(texture, verticallyFlipped: verticallyFlipped, screens: screens)
    }

    private static func unpackScreens(_ packed: [[NSNumber]]) -> [RBTranslationScreenRegion] {
        var regions: [RBTranslationScreenRegion] = []
        regions.reserveCapacity(packed.count)
        for row in packed where row.count >= 10 {
            let idx = row[0].intValue
            let src = CGRect(
                x: row[1].doubleValue,
                y: row[2].doubleValue,
                width: row[3].doubleValue,
                height: row[4].doubleValue
            )
            let dst = CGRect(
                x: row[5].doubleValue,
                y: row[6].doubleValue,
                width: row[7].doubleValue,
                height: row[8].doubleValue
            )
            let rot = row[9].intValue
            regions.append(
                RBTranslationScreenRegion(
                    screenIndex: idx,
                    sourceRect: src,
                    outputRect: dst,
                    rotationSteps: rot
                )
            )
        }
        return regions.isEmpty ? [.fullScreen] : regions
    }

    /// Thread-safe, ultra-fast check safe to call on any render or emulation thread.
    @objc public func wantsFrameNow() -> Bool {
        gate.wantsFrameNow()
    }

    /// Thread-safe non-blocking submission of a raw pre-interpolation Metal texture.
    public func submitMetalTexture(
        _ texture: any MTLTexture,
        verticallyFlipped: Bool = false,
        screens: [RBTranslationScreenRegion]?
    ) {
        let slot = gate.claimCaptureSlot()
        guard slot.claimed else { return }

        let activeScreens = (screens?.isEmpty == false) ? screens! : [.fullScreen]
        metalCapture.captureAsync(
            texture: texture,
            screens: activeScreens,
            verticallyFlipped: verticallyFlipped,
            forceRefresh: slot.forceRefresh
        ) { [weak self] captured in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.receivedDirectMetalFrames = true
            }
            Task.detached(priority: .utility) { [weak self] in
                await self?.worker.submit(captured)
            }
        }
    }

    @objc public func setNeedsLayoutUpdate() {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.layoutOverlayAndQuickButton()
            await self.worker.resetVisualState()
        }
    }

    @objc public func setPaused(_ paused: Bool) {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.isPaused = paused
            self.updateGateAndScheduler()
            if paused {
                self.overlayView?.alpha = 0.0
            } else if self.settings.enabled {
                self.overlayView?.alpha = 1.0
            }
        }
    }

    @objc public func triggerManualTranslation() {
        Task { @MainActor [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.manualFallbackWork?.cancel()
            self.manualFallbackWork = nil
            self.manualRetryWork?.cancel()
            self.manualRetryWork = nil

            // Unpause proactively so immediate translation runs cleanly even if the menu
            // dismissal animation callback arrives a moment later.
            self.isPaused = false
            if !self.settings.enabled {
                self.settings.enabled = true
                if let gameId = self.gameId {
                    self.store.saveSettings(self.settings, forGameId: gameId)
                } else {
                    self.store.saveGlobalDefaults(self.settings)
                }
                self.applySettingsOnMain(self.settings)
            } else {
                self.ensureOverlayInstalled()
                self.updateGateAndScheduler()
            }

            self.overlayView?.alpha = 1.0
            self.overlayView?.showStatusBanner(
                RBTranslationLocale.string("status_scanning", locale: self.uiLocale),
                duration: 2.2
            )
            self.gate.requestManualTrigger()

            // For engines using isolated renderView capture (or as fallback if a static Metal game
            // hasn't presented a fresh drawable yet), capture right after menu dismissal settles.
            if !self.receivedDirectMetalFrames {
                let firstPass = DispatchWorkItem { [weak self] in
                    guard let self, !self.isInvalidated, self.settings.enabled, !self.receivedDirectMetalFrames else { return }
                    self.captureRenderViewIfNeeded(forceRefresh: true)
                }
                self.manualFallbackWork = firstPass
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: firstPass)
            } else if self.renderViewProvider != nil {
                // If a Metal-push engine is on a completely static screen and no drawable arrives within 420 ms,
                // fall back gracefully to capturing its isolated renderView.
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self, !self.isInvalidated, self.settings.enabled, self.gate.hasPendingManualTrigger() else { return }
                    self.captureRenderViewIfNeeded(forceRefresh: true)
                }
                self.manualFallbackWork = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.42, execute: fallback)
            }
        }
    }

    @MainActor
    @objc(makeSettingsViewControllerWithOnDismiss:)
    public func makeSettingsViewController(onDismiss: (() -> Void)?) -> UIViewController {
        makeSettingsViewController(onDismiss: onDismiss, onCloseAndResume: nil)
    }

    @MainActor
    @objc(makeSettingsViewControllerWithOnDismiss:onCloseAndResume:)
    public func makeSettingsViewController(
        onDismiss: (() -> Void)?,
        onCloseAndResume: (() -> Void)?
    ) -> UIViewController {
        let activeGameScopeKey = RBTranslationGlossary.gameScopeKey(gameId: gameId, gameTitle: gameTitle)
        return RBTranslationMenuViewController(
            gameId: gameId,
            gameTitle: gameTitle,
            locale: uiLocale,
            store: store,
            translator: translator,
            metricsProvider: { [metrics] in metrics.snapshot() },
            detectedSourceProvider: { [weak self] in self?.detectedSourceLanguage },
            missingModelPairProvider: { [weak self] in self?.missingModelPair },
            onSettingsChanged: { [weak self] updated in
                self?.applySettingsOnMain(updated)
            },
            onManualTranslateRequested: { [weak self] in
                self?.triggerManualTranslation()
            },
            onClearCacheRequested: { [worker] in
                RBTranslationGameProfileStore.shared.clearProfile(forGameScope: activeGameScopeKey)
                Task {
                    await RBTranslationCache.shared.clearAll()
                    await worker.clearLearnedSessionMemory()
                }
            },
            onDismiss: onDismiss,
            onCloseAndResume: onCloseAndResume
        )
    }

    @MainActor
    @objc(presentSettingsFromViewController:onDismiss:)
    public func presentSettings(from presenter: UIViewController, onDismiss: (() -> Void)?) {
        presentSettings(from: presenter, onDismiss: onDismiss, onCloseAndResume: nil)
    }

    @MainActor
    @objc(presentSettingsFromViewController:onDismiss:onCloseAndResume:)
    public func presentSettings(
        from presenter: UIViewController,
        onDismiss: (() -> Void)?,
        onCloseAndResume: (() -> Void)?
    ) {
        let menu = makeSettingsViewController(onDismiss: onDismiss, onCloseAndResume: onCloseAndResume)
        if let nav = presenter.navigationController {
            nav.pushViewController(menu, animated: true)
            return
        }
        let nav = UINavigationController(rootViewController: menu)
        nav.overrideUserInterfaceStyle = .dark
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large(), .medium()]
            sheet.prefersGrabberVisible = true
        }
        presenter.present(nav, animated: true)
    }

    @objc public func invalidate() {
        gate.invalidate()
        metalCapture.releaseResources()
        metrics.flushNow(reason: "session_end")

        let cleanup: @MainActor () -> Void = {
            self.isInvalidated = true
            self.releaseIdleTimerLease()
            self.manualFallbackWork?.cancel()
            self.manualFallbackWork = nil
            self.manualRetryWork?.cancel()
            self.manualRetryWork = nil
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.currentPollInterval = 0
            self.hasActiveOverlayBlocks = false
            self.restoreTrackedMetalLayers()
            self.overlayView?.clear()
            self.overlayView?.removeFromSuperview()
            self.overlayView = nil
            self.quickButton?.removeFromSuperview()
            self.quickButton = nil
            self.renderViewProvider = nil
            self.screenDescriptorsProvider = nil
            for token in self.observers {
                NotificationCenter.default.removeObserver(token)
            }
            self.observers.removeAll()
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { cleanup() }
        } else {
            Task { @MainActor in cleanup() }
        }
        Task { [worker] in
            await worker.resetVisualState()
        }
    }

    // MARK: - MainActor internals

    @MainActor
    private func acquireIdleTimerLease() {
        guard !isInvalidated, !holdsIdleTimerLease else { return }
        holdsIdleTimerLease = true
        Self.activeIdleTimerLeases += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    @MainActor
    private func releaseIdleTimerLease() {
        guard holdsIdleTimerLease else { return }
        holdsIdleTimerLease = false
        Self.activeIdleTimerLeases = max(0, Self.activeIdleTimerLeases - 1)
        if Self.activeIdleTimerLeases == 0 {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @MainActor
    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let resign = nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.releaseIdleTimerLease()
                self?.setPaused(true)
            }
        }
        let active = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.acquireIdleTimerLease()
                self?.setPaused(false)
            }
        }
        let thermal = nc.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateGateAndScheduler()
            }
        }
        let memoryWarning = nc.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure()
            }
        }
        observers = [resign, active, thermal, memoryWarning]
    }

    @MainActor
    private func handleMemoryPressure() {
        metalCapture.releaseResources()
        Task {
            await RBTranslationCache.shared.trimMemory(keepFraction: 0.25)
        }
        updateGateAndScheduler()
    }

    @MainActor
    private func applySettingsOnMain(_ updated: RBTranslationSettings) {
        guard !isInvalidated else { return }
        settings = updated.clamped()
        lastModelNoticeKey = nil

        if !settings.enabled {
            // Zero overhead invariant: release all GPU, timer, and overlay resources when disabled.
            manualFallbackWork?.cancel()
            manualFallbackWork = nil
            manualRetryWork?.cancel()
            manualRetryWork = nil
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.currentPollInterval = 0
            self.hasActiveOverlayBlocks = false
            restoreTrackedMetalLayers()
            metalCapture.releaseResources()
            overlayView?.clear()
            overlayView?.removeFromSuperview()
            overlayView = nil
            quickButton?.removeFromSuperview()
            quickButton = nil
            RBTranslationAppleEngine.shared.teardownIfIdle()
        } else {
            ensureRenderViewReadableIfNeeded()
            ensureOverlayInstalled()
            overlayView?.apply(settings: settings)
            overlayView?.alpha = isPaused ? 0.0 : 1.0
            updateQuickButtonVisibility()
        }

        Task { [worker, settings] in
            await worker.updateSettings(settings)
        }
        updateGateAndScheduler()
        refreshInstalledLanguagesAndOfflineFlag()
    }

    /// Ensures engines that capture via `renderViewProvider` (`drawHierarchy`) have `framebufferOnly = false`
    /// on their `CAMetalLayer` ONLY while translation is enabled, restoring original state on disable.
    @MainActor
    private func ensureRenderViewReadableIfNeeded() {
        guard settings.enabled, !receivedDirectMetalFrames, let root = renderViewProvider?() else {
            return
        }
        var candidates: [UIView] = [root]
        for child in root.subviews {
            candidates.append(child)
            candidates.append(contentsOf: child.subviews)
        }
        for view in candidates {
            guard let metalLayer = view.layer as? CAMetalLayer else { continue }
            if metalLayer.framebufferOnly {
                let alreadyTracked = trackedMetalLayers.contains { $0.layer === metalLayer }
                if !alreadyTracked {
                    trackedMetalLayers.append(
                        RBTrackedMetalLayer(layer: metalLayer, originalFramebufferOnly: true)
                    )
                }
                metalLayer.framebufferOnly = false
            }
        }
    }

    @MainActor
    private func restoreTrackedMetalLayers() {
        for tracked in trackedMetalLayers {
            tracked.layer?.framebufferOnly = tracked.originalFramebufferOnly
        }
        trackedMetalLayers.removeAll()
    }

    @MainActor
    private func ensureOverlayInstalled() {
        guard let container = overlayContainer else { return }
        if overlayView == nil {
            let overlay = RBTranslationOverlayView(frame: container.bounds)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(overlay)
            overlayView = overlay
        }
        layoutOverlayAndQuickButton()
    }

    @MainActor
    private func updateQuickButtonVisibility() {
        let shouldShow = settings.enabled && !settings.continuousMode && settings.showQuickTranslateButton
        guard shouldShow else {
            quickButton?.removeFromSuperview()
            quickButton = nil
            return
        }
        guard let container = overlayContainer else { return }
        if quickButton == nil {
            let title = RBTranslationLocale.string("quick_button_pill", locale: uiLocale)
            let button = RBTranslationQuickTriggerButton(title: title) { [weak self] in
                self?.triggerManualTranslation()
            }
            container.addSubview(button)
            quickButton = button
        }
        layoutOverlayAndQuickButton()
    }

    @MainActor
    private func layoutOverlayAndQuickButton() {
        guard let container = overlayContainer else { return }
        if let overlay = overlayView {
            overlay.frame = container.bounds
            overlay.setNeedsLayout()
            container.bringSubviewToFront(overlay)
        }

        if let button = quickButton {
            button.sizeToFit()
            let insets = container.safeAreaInsets
            let x = container.bounds.maxX - insets.right - button.bounds.width - 14.0
            let y = container.bounds.minY + insets.top + 14.0
            button.frame = CGRect(
                x: max(insets.left + 8.0, x),
                y: max(8.0, y),
                width: button.bounds.width,
                height: max(34.0, button.bounds.height)
            )
            container.bringSubviewToFront(button)
        }
    }

    @MainActor
    public static func adaptiveIntervalSeconds(
        thermalState: ProcessInfo.ThermalState,
        usesDirectMetal: Bool,
        unchangedStreak: Int,
        awaitingSettle: Bool = false,
        hasActiveOverlay: Bool = false
    ) -> TimeInterval {
        if awaitingSettle {
            switch thermalState {
            case .nominal:
                return usesDirectMetal ? 0.12 : 0.14
            case .fair:
                return usesDirectMetal ? 0.15 : 0.18
            case .serious:
                return usesDirectMetal ? 0.18 : 0.22
            case .critical:
                return usesDirectMetal ? 0.30 : 0.35
            @unknown default:
                return 0.18
            }
        }
        var base: TimeInterval = usesDirectMetal ? 0.22 : 0.26
        switch thermalState {
        case .nominal:
            break
        case .fair:
            base *= 1.20
        case .serious:
            base *= 1.50
        case .critical:
            base *= 2.60
        @unknown default:
            base *= 1.30
        }
        // Back off gently when the screen or locked dialogue has been visually static for several consecutive checks,
        // while staying responsive when an active overlay is on screen so menu switches & page advances clear fast.
        if unchangedStreak >= 3 {
            if hasActiveOverlay {
                base = min(base * 1.25, 0.38)
            } else {
                base = min(base * 1.45, 0.62)
            }
        }
        return base
    }

    @MainActor
    private func applyAdaptiveCadenceHint(awaitingSettle: Bool, unchangedStreak: Int) {
        guard !isInvalidated, settings.enabled else { return }
        let overlayActive = hasActiveOverlayBlocks || (overlayView?.hasActiveBlocks ?? false)
        let nextInterval = Self.adaptiveIntervalSeconds(
            thermalState: ProcessInfo.processInfo.thermalState,
            usesDirectMetal: receivedDirectMetalFrames,
            unchangedStreak: unchangedStreak,
            awaitingSettle: awaitingSettle,
            hasActiveOverlay: overlayActive
        )
        gate.configure(
            enabled: settings.enabled,
            continuousMode: settings.continuousMode,
            paused: isPaused,
            minIntervalSeconds: nextInterval
        )
        metrics.updateMode(
            enabled: settings.enabled,
            continuousMode: settings.continuousMode,
            cadenceMs: Int((nextInterval * 1000.0).rounded()),
            offlineReady: metrics.snapshot().offlineReady
        )
        reschedulePollTimerIfNeeded(interval: nextInterval)
    }

    @MainActor
    private func reschedulePollTimerIfNeeded(interval: TimeInterval) {
        guard !receivedDirectMetalFrames,
              settings.enabled,
              settings.continuousMode,
              !isPaused,
              !isInvalidated,
              renderViewProvider != nil
        else {
            return
        }
        guard abs(interval - currentPollInterval) >= 0.04 || pollTimer == nil else {
            return
        }
        pollTimer?.invalidate()
        currentPollInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.receivedDirectMetalFrames else { return }
                self.captureRenderViewIfNeeded(forceRefresh: false)
            }
        }
        timer.tolerance = min(0.05, interval * 0.12)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    @MainActor
    private func updateGateAndScheduler() {
        let thermal = ProcessInfo.processInfo.thermalState
        let overlayActive = hasActiveOverlayBlocks || (overlayView?.hasActiveBlocks ?? false)
        let interval = Self.adaptiveIntervalSeconds(
            thermalState: thermal,
            usesDirectMetal: receivedDirectMetalFrames,
            unchangedStreak: 0,
            hasActiveOverlay: overlayActive
        )
        gate.configure(
            enabled: settings.enabled && !isInvalidated,
            continuousMode: settings.continuousMode,
            paused: isPaused,
            minIntervalSeconds: interval
        )
        metrics.updateMode(
            enabled: settings.enabled,
            continuousMode: settings.continuousMode,
            cadenceMs: Int((interval * 1000.0).rounded()),
            offlineReady: metrics.snapshot().offlineReady
        )

        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0

        // Only run the isolated renderView timer when enabled, continuous, unpaused, and a renderViewProvider exists.
        guard settings.enabled,
              settings.continuousMode,
              !isPaused,
              !isInvalidated,
              renderViewProvider != nil
        else {
            return
        }

        currentPollInterval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.receivedDirectMetalFrames else { return }
                self.captureRenderViewIfNeeded(forceRefresh: false)
            }
        }
        timer.tolerance = min(0.05, interval * 0.12)
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    @MainActor
    private func captureRenderViewIfNeeded(forceRefresh: Bool) {
        guard settings.enabled, !isPaused, !isInvalidated else { return }
        ensureRenderViewReadableIfNeeded()
        guard let renderView = renderViewProvider?() else { return }
        let screens = screenDescriptorsProvider?() ?? [.fullScreen]
        let excludedUIViews: [UIView] = [overlayView, quickButton].compactMap { $0 }
        guard let frame = RBTranslationMetalCapture.captureIsolatedRenderView(
            renderView,
            screens: screens,
            maxDimension: 1024,
            forceRefresh: forceRefresh,
            excluding: excludedUIViews
        ) else {
            return
        }
        Task.detached(priority: .utility) { [worker] in
            await worker.submit(frame)
        }
    }

    @MainActor
    private func applyPipelineResult(
        blocks: [RBTranslatedTextBlock],
        settings snapshotSettings: RBTranslationSettings,
        notice: RBTranslationPipelineNotice,
        wasManual: Bool
    ) {
        guard !isInvalidated, self.settings.enabled else { return }
        hasActiveOverlayBlocks = !blocks.isEmpty
        ensureOverlayInstalled()
        overlayView?.alpha = isPaused ? 0.0 : 1.0
        overlayView?.update(blocks: blocks, settings: snapshotSettings)

        switch notice {
        case .none:
            if !blocks.isEmpty {
                missingModelPair = nil
                overlayView?.hideStatusBanner(animated: true)
            }
        case .noTextDetected:
            if wasManual {
                overlayView?.showStatusBanner(
                    RBTranslationLocale.string("status_no_text", locale: uiLocale),
                    duration: 2.5
                )
            }
        case .alreadyInTargetLanguage:
            missingModelPair = nil
            if wasManual {
                overlayView?.showStatusBanner(
                    RBTranslationLocale.string("status_same_language", locale: uiLocale),
                    duration: 2.5
                )
            }
        case let .modelNotInstalled(missingSrc, missingDst):
            detectedSourceLanguage = missingSrc
            missingModelPair = (source: missingSrc, target: missingDst)
            let noticeKey = "\(missingSrc)->\(missingDst)"
            let now = ProcessInfo.processInfo.systemUptime
            if wasManual || lastModelNoticeKey != noticeKey || (now - lastModelNoticeUptime) >= 30.0 {
                lastModelNoticeKey = noticeKey
                lastModelNoticeUptime = now
                let srcTag = RBTranslationLocale.shortLanguageTag(missingSrc, uiLocale: uiLocale)
                let dstTag = RBTranslationLocale.shortLanguageTag(missingDst, uiLocale: uiLocale)
                let template = RBTranslationLocale.string("status_model_required", locale: uiLocale)
                let formatted = String(format: template, srcTag, dstTag)
                overlayView?.showStatusBanner(formatted, duration: 4.5)
            }
        }

        // Adaptive cadence is continuously updated via `cadenceHintHandler` on both OCR and skipped passes.
    }

    @MainActor
    private func refreshInstalledLanguagesAndOfflineFlag() {
        let src = settings.sourceLanguage
        let dst = settings.targetLanguage
        let enabled = settings.enabled
        let continuous = settings.continuousMode
        let activeTranslator = translator
        Task { [metrics, worker] in
            let installedSources = await activeTranslator.installedSourceLanguages(forTarget: dst)
            await worker.updateInstalledSourceLanguages(installedSources, forTarget: dst)

            let offlineReady: Bool
            if src == "auto" {
                offlineReady = !installedSources.isEmpty
            } else {
                let status = await activeTranslator.checkAvailability(
                    sourceLanguage: src,
                    targetLanguage: dst
                )
                offlineReady = (status == .installed)
            }
            metrics.updateMode(
                enabled: enabled,
                continuousMode: continuous,
                cadenceMs: metrics.snapshot().cadenceIntervalMs,
                offlineReady: offlineReady
            )
        }
    }
}

/// Static ObjC-visible facade helpers used by `RewindTranslationObjCBridge.m`.
@objc(RBTranslationBridgeFacade)
public final class RBTranslationBridgeFacade: NSObject {
    @objc(menuTitleForLocale:)
    public static func menuTitle(locale: String?) -> String {
        RBTranslationLocale.string("menu_title", locale: locale ?? RBTranslationSettingsStore.shared.appLocale)
    }

    @objc(menuSummaryForGameId:locale:)
    public static func menuSummary(gameId: String?, locale: String?) -> String {
        let settings = RBTranslationSettingsStore.shared.settings(forGameId: gameId)
        return RBTranslationLocale.menuSummary(
            settings: settings,
            locale: locale ?? RBTranslationSettingsStore.shared.appLocale
        )
    }

    @objc(setAppLocale:)
    public static func setAppLocale(_ locale: String?) {
        RBTranslationSettingsStore.shared.setAppLocale(locale)
    }
}
