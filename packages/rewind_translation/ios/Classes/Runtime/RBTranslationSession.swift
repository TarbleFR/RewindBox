import Foundation
import Metal
import os
import UIKit

/// Serialized off-main pipeline actor executing visual change detection, Vision OCR,
/// dialogue grouping, two-level caching, Apple Translation batching, and temporal stabilization.
///
/// Bounded queue policy: at most 1 frame is actively processed and at most 1 newer pending frame
/// is held; any superseded frame is dropped immediately so latency stays fresh and RAM stays flat.
public actor RBTranslationPipelineWorker {
    private let visionEngine: RBTranslationVisionEngine
    private let translator: any RBTextTranslating
    private let cache: RBTranslationCache
    private let metrics: RBTranslationMetricsJournal

    private var changeDetector = RBTranslationChangeDetector()
    private var stabilizer = RBTranslationStabilizer()
    private var lastActiveROIs: [CGRect] = []
    private var pendingFrame: RBTranslationCapturedFrame?
    private var isProcessing: Bool = false
    private var currentSettings: RBTranslationSettings
    private var resultHandler: (@Sendable ([RBTranslatedTextBlock], RBTranslationSettings) -> Void)?
    private var consecutiveUnchangedPasses: Int = 0

    public init(
        settings: RBTranslationSettings,
        visionEngine: RBTranslationVisionEngine = RBTranslationVisionEngine(),
        translator: any RBTextTranslating = RBTranslationAppleEngine.shared,
        cache: RBTranslationCache = .shared,
        metrics: RBTranslationMetricsJournal
    ) {
        self.currentSettings = settings
        self.visionEngine = visionEngine
        self.translator = translator
        self.cache = cache
        self.metrics = metrics
    }

    public func setResultHandler(
        _ handler: (@Sendable ([RBTranslatedTextBlock], RBTranslationSettings) -> Void)?
    ) {
        resultHandler = handler
    }

    public func updateSettings(_ settings: RBTranslationSettings) {
        let languageChanged = currentSettings.sourceLanguage != settings.sourceLanguage
            || currentSettings.targetLanguage != settings.targetLanguage
            || currentSettings.enabled != settings.enabled
        currentSettings = settings
        if languageChanged {
            changeDetector.reset()
            stabilizer.reset()
            lastActiveROIs = []
            consecutiveUnchangedPasses = 0
        }
    }

    public func resetVisualState() {
        changeDetector.reset()
        stabilizer.reset()
        lastActiveROIs = []
        pendingFrame = nil
        consecutiveUnchangedPasses = 0
    }

    public func unchangedStreak() -> Int {
        consecutiveUnchangedPasses
    }

    /// Enqueues the latest captured frame. Drops any older unstarted pending frame immediately.
    public func submit(_ frame: RBTranslationCapturedFrame) {
        guard currentSettings.enabled else { return }
        if isProcessing {
            if pendingFrame != nil {
                metrics.recordFrameDroppedQueue()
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
        let settings = currentSettings
        guard settings.enabled else { return nil }

        // 1. Visual change detection — skip Vision OCR when pixels have not meaningfully changed.
        let signature: RBTranslationChangeDetector.Signature?
        switch frame.payload {
        case let .pixelBuffer(pb):
            signature = changeDetector.signature(from: pb)
        case let .cgImage(img):
            signature = changeDetector.signature(from: img)
        }

        if let signature {
            let changed = changeDetector.evaluateAndCommit(
                signature: signature,
                activeNormalizedROIs: lastActiveROIs,
                force: frame.forceRefresh
            )
            if !changed {
                consecutiveUnchangedPasses = min(consecutiveUnchangedPasses + 1, 20)
                metrics.recordFrameSkippedUnchanged()
                return nil
            }
        }
        consecutiveUnchangedPasses = 0

        // 2. Apple Vision OCR (adapts to .fast automatically under serious/critical thermal state).
        let thermalState = ProcessInfo.processInfo.thermalState
        let useFastOCR = (thermalState == .serious || thermalState == .critical)
        let ocrResult: RBTranslationVisionEngine.OCRResult
        switch frame.payload {
        case let .pixelBuffer(pb):
            ocrResult = visionEngine.recognize(
                pixelBuffer: pb,
                screens: frame.screens,
                preferredSourceLanguage: settings.sourceLanguage,
                useFastRecognition: useFastOCR,
                verticallyFlipped: frame.verticallyFlipped
            )
        case let .cgImage(img):
            ocrResult = visionEngine.recognize(
                cgImage: img,
                screens: frame.screens,
                preferredSourceLanguage: settings.sourceLanguage,
                useFastRecognition: useFastOCR,
                verticallyFlipped: frame.verticallyFlipped
            )
        }

        // 3. Group OCR lines into coherent dialogue boxes / menus / descriptions.
        let grouped = RBTranslationTextGrouper.group(lines: ocrResult.lines)
        guard !grouped.isEmpty else {
            lastActiveROIs = []
            let stabilized = stabilizer.update(with: [], clearImmediatelyOnEmpty: frame.forceRefresh)
            let totalMs = (ProcessInfo.processInfo.systemUptime - frame.capturedAtUptime) * 1000.0
            metrics.recordPipelinePass(
                ocrMs: ocrResult.elapsedMs,
                translationMs: nil,
                endToEndMs: totalMs,
                hits: 0,
                misses: 0
            )
            return stabilized
        }

        lastActiveROIs = grouped.map(\.overlayNormalizedBox)

        let resolvedSource = ocrResult.detectedLanguage
            ?? (settings.sourceLanguage == "auto" ? nil : settings.sourceLanguage)
        let cacheSourceKey = resolvedSource ?? "auto"
        let targetLang = settings.targetLanguage
        let targetIsRTL = RBTranslationLocale.isRightToLeft(language: targetLang)

        // 4. Two-level cache lookup (in-memory LRU + SQLite).
        var cachedTexts: [String: String] = [:]
        var uncachedItems: [(id: String, text: String)] = []
        var hits = 0
        var misses = 0

        for block in grouped {
            if let hit = await cache.lookup(
                sourceLanguage: cacheSourceKey,
                targetLanguage: targetLang,
                text: block.text
            ) {
                cachedTexts[block.id] = hit
                hits += 1
            } else {
                uncachedItems.append((id: block.id, text: block.text))
                misses += 1
            }
        }

        // 5. Batched Apple Translation for cache misses only.
        var freshlyTranslated: [String: String] = [:]
        var translationElapsedMs: Double?
        if !uncachedItems.isEmpty {
            let trStart = CFAbsoluteTimeGetCurrent()
            do {
                freshlyTranslated = try await translator.translateBatch(
                    uncachedItems,
                    sourceLanguage: resolvedSource,
                    targetLanguage: targetLang
                )
                translationElapsedMs = (CFAbsoluteTimeGetCurrent() - trStart) * 1000.0
                for item in uncachedItems {
                    if let translated = freshlyTranslated[item.id] {
                        await cache.store(
                            sourceLanguage: cacheSourceKey,
                            targetLanguage: targetLang,
                            sourceText: item.text,
                            translatedText: translated
                        )
                    }
                }
            } catch {
                // Keep any cached blocks visible; do not flash raw untranslated text over the game.
                translationElapsedMs = (CFAbsoluteTimeGetCurrent() - trStart) * 1000.0
            }
        }

        // 6. Assemble translated blocks and run temporal stabilization.
        var translatedBlocks: [RBTranslatedTextBlock] = []
        translatedBlocks.reserveCapacity(grouped.count)

        for block in grouped {
            let translatedText: String
            let fromCache: Bool
            if let cached = cachedTexts[block.id] {
                translatedText = cached
                fromCache = true
            } else if let fresh = freshlyTranslated[block.id] {
                translatedText = fresh
                fromCache = false
            } else {
                continue
            }
            translatedBlocks.append(
                RBTranslatedTextBlock(
                    stableID: block.id,
                    sourceText: block.text,
                    translatedText: translatedText,
                    targetLanguage: targetLang,
                    isRightToLeft: targetIsRTL,
                    overlayNormalizedBox: block.overlayNormalizedBox,
                    screenIndex: block.screenIndex,
                    screenOutputRect: block.screenOutputRect,
                    lineCount: block.lineCount,
                    fromCache: fromCache
                )
            )
        }

        let stabilized = stabilizer.update(with: translatedBlocks, clearImmediatelyOnEmpty: false)
        let e2eMs = (ProcessInfo.processInfo.systemUptime - frame.capturedAtUptime) * 1000.0
        metrics.recordPipelinePass(
            ocrMs: ocrResult.elapsedMs,
            translationMs: translationElapsedMs,
            endToEndMs: e2eMs,
            hits: hits,
            misses: misses
        )
        return stabilized
    }

    private func drainLoop(startingWith first: RBTranslationCapturedFrame) async {
        var current: RBTranslationCapturedFrame? = first
        while let frame = current {
            if let blocks = await processSingleFrame(frame) {
                let settingsSnapshot = currentSettings
                resultHandler?(blocks, settingsSnapshot)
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
            s.minIntervalSeconds = max(0.25, minIntervalSeconds)
        }
    }

    func requestManualTrigger() {
        state.withLock { s in
            guard s.enabled, !s.invalidated else { return }
            s.pendingManualTrigger = true
            s.nextAllowedUptime = 0
        }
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

/// Central universal real-time translation session shared by every RewindBox engine bridge.
@objc(RBTranslationSwiftSession)
public final class RBTranslationSwiftSession: NSObject, @unchecked Sendable {
    private let engineId: String
    private let gameId: String?
    private let gameTitle: String?
    private let uiLocale: String
    private let store: RBTranslationSettingsStore
    private let metrics: RBTranslationMetricsJournal
    private let metalCapture = RBTranslationMetalCapture(maxDimension: 960)
    private let gate = RBTranslationAtomicGate()
    private let worker: RBTranslationPipelineWorker

    // MainActor-owned UI & scheduling state.
    @MainActor private weak var overlayContainer: UIView?
    @MainActor private var overlayView: RBTranslationOverlayView?
    @MainActor private var quickButton: RBTranslationQuickTriggerButton?
    @MainActor private var renderViewProvider: (() -> UIView?)?
    @MainActor private var screenDescriptorsProvider: (() -> [RBTranslationScreenRegion])?
    @MainActor private var pollTimer: Timer?
    @MainActor private var settings: RBTranslationSettings
    @MainActor private var isPaused: Bool = false
    @MainActor private var isInvalidated: Bool = false
    @MainActor private var receivedDirectMetalFrames: Bool = false
    @MainActor private var observers: [NSObjectProtocol] = []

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
        self.metrics = metricsJournal
        self.overlayContainer = overlayContainer
        self.renderViewProvider = renderViewProvider
        self.screenDescriptorsProvider = screenDescriptorsProvider
        self.settings = initialSettings
        self.worker = RBTranslationPipelineWorker(
            settings: initialSettings,
            translator: translator,
            cache: .shared,
            metrics: metricsJournal
        )
        super.init()

        installLifecycleObservers()
        Task { [weak self, worker] in
            await worker.setResultHandler { [weak self] blocks, snapshotSettings in
                Task { @MainActor [weak self] in
                    self?.applyPipelineResult(blocks: blocks, settings: snapshotSettings)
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
            if !self.settings.enabled {
                self.settings.enabled = true
                if let gameId = self.gameId {
                    self.store.saveSettings(self.settings, forGameId: gameId)
                } else {
                    self.store.saveGlobalDefaults(self.settings)
                }
                self.applySettingsOnMain(self.settings)
            }
            self.gate.requestManualTrigger()
            // If this engine uses isolated renderView capture rather than Metal push, capture right away.
            if !self.receivedDirectMetalFrames {
                self.captureRenderViewIfNeeded(forceRefresh: true)
            }
        }
    }

    @MainActor
    @objc(makeSettingsViewControllerWithOnDismiss:)
    public func makeSettingsViewController(onDismiss: (() -> Void)?) -> UIViewController {
        RBTranslationMenuViewController(
            gameId: gameId,
            gameTitle: gameTitle,
            locale: uiLocale,
            store: store,
            metricsProvider: { [metrics] in metrics.snapshot() },
            onSettingsChanged: { [weak self] updated in
                self?.applySettingsOnMain(updated)
            },
            onManualTranslateRequested: { [weak self] in
                self?.triggerManualTranslation()
            },
            onClearCacheRequested: {
                Task { await RBTranslationCache.shared.clearAll() }
            },
            onDismiss: onDismiss
        )
    }

    @MainActor
    @objc(presentSettingsFromViewController:onDismiss:)
    public func presentSettings(from presenter: UIViewController, onDismiss: (() -> Void)?) {
        let menu = makeSettingsViewController(onDismiss: onDismiss)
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

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isInvalidated = true
            self.pollTimer?.invalidate()
            self.pollTimer = nil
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
        Task { [worker] in
            await worker.resetVisualState()
        }
    }

    // MARK: - MainActor internals

    @MainActor
    private func installLifecycleObservers() {
        let nc = NotificationCenter.default
        let resign = nc.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setPaused(true)
            }
        }
        let active = nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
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

        if !settings.enabled {
            // Zero overhead invariant: release all GPU, timer, and overlay resources when disabled.
            pollTimer?.invalidate()
            pollTimer = nil
            metalCapture.releaseResources()
            overlayView?.clear()
            overlayView?.removeFromSuperview()
            overlayView = nil
            quickButton?.removeFromSuperview()
            quickButton = nil
            RBTranslationAppleEngine.shared.teardownIfIdle()
        } else {
            ensureOverlayInstalled()
            overlayView?.apply(settings: settings)
            updateQuickButtonVisibility()
        }

        Task { [worker, settings] in
            await worker.updateSettings(settings)
        }
        updateGateAndScheduler()
        refreshOfflineMetricsFlag()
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
        overlayView?.frame = container.bounds
        overlayView?.setNeedsLayout()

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
        unchangedStreak: Int
    ) -> TimeInterval {
        var base: TimeInterval = usesDirectMetal ? 0.45 : 0.65
        switch thermalState {
        case .nominal:
            break
        case .fair:
            base *= 1.45
        case .serious:
            base *= 2.40
        case .critical:
            base *= 3.80
        @unknown default:
            base *= 1.50
        }
        // Back off gently when the screen has been visually static for several consecutive checks.
        if unchangedStreak >= 3 {
            base = min(base * 1.60, 2.20)
        }
        return base
    }

    @MainActor
    private func updateGateAndScheduler() {
        let thermal = ProcessInfo.processInfo.thermalState
        let interval = Self.adaptiveIntervalSeconds(
            thermalState: thermal,
            usesDirectMetal: receivedDirectMetalFrames,
            unchangedStreak: 0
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

        // Only run the isolated renderView timer when enabled, continuous, unpaused, and a renderViewProvider exists.
        guard settings.enabled,
              settings.continuousMode,
              !isPaused,
              !isInvalidated,
              renderViewProvider != nil
        else {
            return
        }

        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.receivedDirectMetalFrames else { return }
                self.captureRenderViewIfNeeded(forceRefresh: false)
            }
        }
        timer.tolerance = interval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    @MainActor
    private func captureRenderViewIfNeeded(forceRefresh: Bool) {
        guard settings.enabled, !isPaused, !isInvalidated else { return }
        guard let renderView = renderViewProvider?() else { return }
        let screens = screenDescriptorsProvider?() ?? [.fullScreen]
        guard let frame = RBTranslationMetalCapture.captureIsolatedRenderView(
            renderView,
            screens: screens,
            maxDimension: 960,
            forceRefresh: forceRefresh
        ) else {
            return
        }
        Task.detached(priority: .utility) { [worker] in
            await worker.submit(frame)
        }
    }

    @MainActor
    private func applyPipelineResult(blocks: [RBTranslatedTextBlock], settings snapshotSettings: RBTranslationSettings) {
        guard !isInvalidated, self.settings.enabled else { return }
        ensureOverlayInstalled()
        overlayView?.update(blocks: blocks, settings: snapshotSettings)

        // Dynamically adjust adaptive cadence according to thermal pressure and screen stability.
        Task { [weak self, worker] in
            let streak = await worker.unchangedStreak()
            await MainActor.run { [weak self] in
                guard let self, !self.isInvalidated else { return }
                let nextInterval = Self.adaptiveIntervalSeconds(
                    thermalState: ProcessInfo.processInfo.thermalState,
                    usesDirectMetal: self.receivedDirectMetalFrames,
                    unchangedStreak: streak
                )
                self.gate.configure(
                    enabled: self.settings.enabled,
                    continuousMode: self.settings.continuousMode,
                    paused: self.isPaused,
                    minIntervalSeconds: nextInterval
                )
            }
        }
    }

    @MainActor
    private func refreshOfflineMetricsFlag() {
        let src = settings.sourceLanguage
        let dst = settings.targetLanguage
        let enabled = settings.enabled
        let continuous = settings.continuousMode
        Task { [metrics] in
            let status = await RBTranslationAppleEngine.shared.checkAvailability(
                sourceLanguage: src,
                targetLanguage: dst
            )
            metrics.updateMode(
                enabled: enabled,
                continuousMode: continuous,
                cadenceMs: metrics.snapshot().cadenceIntervalMs,
                offlineReady: status == .installed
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
