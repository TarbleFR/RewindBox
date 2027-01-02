import Darwin
import UIKit
import Metal
import QuartzCore
import SwiftUI
#if canImport(rewind_translation)
import rewind_translation
#endif

private final class MeloNXObservedMetalLayer: CAMetalLayer {
    private let observationLock = NSLock()
    private var presentedFrames: UInt64 = 0
    private var lastPresented: CFTimeInterval = 0
    private var lastAcquired: CFTimeInterval = 0
    private var pacing = MeloNXPerfJournal.Presentation()
    var firstPresentation: (() -> Void)?
    var translationWantsFrame: (() -> Bool)?
    var translationFrameTap: ((MTLTexture) -> Void)?
    var frameCount: UInt64 { observationLock.lock(); defer { observationLock.unlock() }; return presentedFrames }
    // Gaps between presentations and between drawable requests for the
    // performance journal; the longest gap and wait and both lists reset on
    // each read.
    func presentation() -> MeloNXPerfJournal.Presentation {
        observationLock.lock(); defer { observationLock.unlock() }
        var result = pacing
        result.frames = presentedFrames
        pacing.maxGapMs = 0
        pacing.gapsMs.removeAll(keepingCapacity: true)
        pacing.acquireGapsMs.removeAll(keepingCapacity: true)
        pacing.maxAcquireWaitMs = 0
        return result
    }
    // A pause is not a held frame: the next presentation starts a new gap.
    func restartPacing() { observationLock.lock(); lastPresented = 0; lastAcquired = 0; observationLock.unlock() }
    private var pendingFramebufferOnlyUpdate = false
    override func nextDrawable() -> CAMetalDrawable? {
        let wantsTranslation = translationWantsFrame?() == true
        let desiredFramebufferOnly = !wantsTranslation
        if framebufferOnly != desiredFramebufferOnly {
            observationLock.lock()
            let shouldDispatch = !pendingFramebufferOnlyUpdate
            if shouldDispatch { pendingFramebufferOnlyUpdate = true }
            observationLock.unlock()
            if shouldDispatch {
                if Thread.isMainThread {
                    self.framebufferOnly = desiredFramebufferOnly
                    self.observationLock.lock()
                    self.pendingFramebufferOnlyUpdate = false
                    self.observationLock.unlock()
                } else {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        let latestWants = self.translationWantsFrame?() == true
                        let latestDesired = !latestWants
                        if self.framebufferOnly != latestDesired {
                            self.framebufferOnly = latestDesired
                        }
                        self.observationLock.lock()
                        self.pendingFramebufferOnlyUpdate = false
                        self.observationLock.unlock()
                    }
                }
            }
        }
        // Measurement only: the host time the engine asked for a drawable, read
        // before CAMetalLayer waits for a free one (the display or compositor
        // may hold them all), and the longest such wait. Only requests that
        // return a drawable are recorded, bounded like the presentation gaps.
        // The drawable is unchanged.
        let requested = CACurrentMediaTime()
        guard let drawable = super.nextDrawable() else { return nil }
        let waitMs = (CACurrentMediaTime() - requested) * 1000
        observationLock.lock()
        pacing.maxAcquireWaitMs = max(pacing.maxAcquireWaitMs, waitMs)
        if lastAcquired > 0, requested > lastAcquired,
           pacing.acquireGapsMs.count < MeloNXPerfJournal.Presentation.gapLimit {
            pacing.acquireGapsMs.append(UInt16(min(((requested - lastAcquired) * 1000).rounded(), 65535)))
        }
        lastAcquired = requested
        observationLock.unlock()
        MeloNXLiveCapture.shared.noteAcquire(time:requested, waitMs:waitMs)
        let tex = drawable.texture
        drawable.addPresentedHandler { [weak self] value in
            guard let self, value.presentedTime > 0 else { return }
            self.translationFrameTap?(tex)
            self.observationLock.lock()
            self.presentedFrames += 1
            let first = self.presentedFrames == 1
            let presented = self.presentedFrames
            if self.lastPresented > 0, value.presentedTime > self.lastPresented {
                let gap = (value.presentedTime - self.lastPresented) * 1000
                self.pacing.maxGapMs = max(self.pacing.maxGapMs, gap)
                if gap > 20 { self.pacing.over20 += 1 }
                if gap > 40 { self.pacing.over40 += 1 }
                if gap > 50 { self.pacing.over50 += 1 }
                if gap > 100 { self.pacing.over100 += 1 }
                if self.pacing.gapsMs.count < MeloNXPerfJournal.Presentation.gapLimit {
                    self.pacing.gapsMs.append(UInt16(min(gap.rounded(), 65535)))
                }
            }
            self.lastPresented = max(self.lastPresented, value.presentedTime)
            self.observationLock.unlock()
            MeloNXLiveCapture.shared.notePresented(time:value.presentedTime, frame:presented)
            if first { DispatchQueue.main.async { [weak self] in self?.firstPresentation?() } }
        }
        return drawable
    }
}

private final class MeloNXProMotionProxy: NSObject {
    @objc func tick() {}
}

#if canImport(rewind_translation)
private enum MeloNXLiveGpuTimingBridge {
    typealias Fn = @convention(c) (UnsafeMutablePointer<Double>?, UnsafeMutablePointer<Double>?, UnsafeMutablePointer<UInt64>?) -> Int32
    static let queryFn: Fn? = {
        let name = "neostation_melonx_live_gpu_timing"
        let candidates: [URL?] = [
            Bundle.main.privateFrameworksURL?.appendingPathComponent("MeloNXCore.framework/MeloNXCore"),
            Bundle(for: MeloNXMetalSessionViewController.self).privateFrameworksURL?.appendingPathComponent("MeloNXCore.framework/MeloNXCore")
        ]
        for url in candidates {
            guard let path = url?.path,
                  let handle = dlopen(path, RTLD_NOLOAD | RTLD_LOCAL),
                  let sym = dlsym(handle, name) else { continue }
            return unsafeBitCast(sym, to: Fn.self)
        }
        if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) {
            return unsafeBitCast(sym, to: Fn.self)
        }
        return nil
    }()

    static func query() -> (gpuMs: Double, presentGpuMs: Double, configKey: UInt64)? {
        guard let fn = queryFn else { return nil }
        var gpuMs: Double = -1.0
        var presentMs: Double = -1.0
        var cfgKey: UInt64 = 0
        guard fn(&gpuMs, &presentMs, &cfgKey) != 0 else { return nil }
        return (gpuMs, presentMs, cfgKey)
    }
}
#endif

private final class MeloNXMetalSurface: UIView {
    override class var layerClass: AnyClass { MeloNXObservedMetalLayer.self }
    var metalLayer: MeloNXObservedMetalLayer { layer as! MeloNXObservedMetalLayer }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale = max(1, window?.windowScene?.screen.scale ?? traitCollection.displayScale)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }
}

private struct MeloNXTouchOverlay: View {
    @ObservedObject var router: MeloNXInputRouter
    var body: some View {
        if !router.hideWithController || router.controllerCount == 0 {
            ControllerView(controller:router,isEditing:false,gameId:router.gameID,gameName:router.gameName)
        }
    }
}

private final class MeloNXEditorHost: UIHostingController<AnyView> {
    var closed: (() -> Void)?
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        let mask = MeloNXOrientationGameMask()
        return mask.rawValue != 0 ? mask : super.supportedInterfaceOrientations
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if presentingViewController == nil { let callback = closed; closed = nil; callback?() }
    }
}

final class MeloNXMetalSessionViewController: UIViewController {
    private let host: MeloNXSessionHost
    private let runtime: MeloNXRuntimeAPI?
    private let titleID: String?
    private var isHogwarts: Bool { titleID?.uppercased() == MeloNXHogwartsGraphics.titleID }
    private let game: URL
    private let locale: String
    private let beforeRun: (() -> Bool)?
    private let firstFrame: () -> Void
    private let finished: (Result<Void, MeloNXHostError>) -> Void
    private var settings: [String:Any]
    private let saveSettings: ([String:Any], @escaping (Bool)->Void)->Void
    private let bridgeInvoke: ((String, [String:Any], @escaping (Any?)->Void)->Void)?
    private weak var activeMenuNav: MeloNXSessionNavigationController?
    private var generation: Int64?
    private var saving = false
    private var memoryGraph: MeloNXMemoryGraph?
    #if canImport(rewind_translation)
    private var perfHud: RBPerformanceHudView?
    private let gpuDvfsEstimator = RBGpuDvfsEstimator()
    private var perfHudTimer: DispatchSourceTimer?
    private var lastHudCpuSample: (time: Double, seconds: Double)?
    #endif
    private var visible = false
    private var started = false
    private var ready = false
    private var closing = false
    private var pauseReasons = Set<String>()
    private var lastAppliedPaused: Bool?
    private var observers: [NSObjectProtocol] = []
    private var backgroundDrainTask: UIBackgroundTaskIdentifier = .invalid
    private var ssdSweepTimer: DispatchSourceTimer?
    private var proMotionLink: CADisplayLink?
    private let surface = MeloNXMetalSurface()
    private let spinner = UIActivityIndicatorView(style:.large)
    private let menuButton = UIButton(type:.system)
    private var router: MeloNXInputRouter?
    private var controls: UIHostingController<AnyView>?
    // The player's Switch controller skin, when one is chosen (MeloNXSkinSession).
    private var initialSkinOverlay: MeloNXSkinOverlay?
    private var skinSession: MeloNXSkinSession?
    private var surfaceFill: [NSLayoutConstraint] = []
    private var perf: MeloNXPerfJournal?
    #if canImport(rewind_translation)
    private var translationSession: RBTranslationSwiftSession?
    #endif
    private let diagnosticContext = MeloNXStdioCapture.sessionContext
    var presentedFrameCount: UInt64 { surface.metalLayer.frameCount }

    init(host: MeloNXSessionHost, game: URL, locale: String,
         runtime: MeloNXRuntimeAPI? = nil, titleID: String? = nil,
         settings: [String:Any] = [:],
         saveSettings: @escaping ([String:Any], @escaping (Bool)->Void)->Void = { _, done in done(false) },
         bridgeInvoke: ((String, [String:Any], @escaping (Any?)->Void)->Void)? = nil,
         beforeRun: (() -> Bool)? = nil,
         firstFrame: @escaping () -> Void = {},
         finished: @escaping (Result<Void, MeloNXHostError>) -> Void) {
        self.host = host; self.game = game; self.locale = locale; self.titleID = titleID
        self.runtime = runtime; self.beforeRun = beforeRun
        self.settings = settings; self.saveSettings = saveSettings; self.bridgeInvoke = bridgeInvoke
        self.firstFrame = firstFrame; self.finished = finished
        let candidateSkin = MeloNXSkinOverlay(gameKey: game.lastPathComponent)
        self.initialSkinOverlay = candidateSkin.hasSkin ? candidateSkin : nil
        super.init(nibName:nil,bundle:nil)
        modalPresentationStyle = .fullScreen; isModalInPresentation = true
    }

    var hasSkin: Bool { (skinSession?.overlay ?? initialSkinOverlay)?.hasSkin == true }

    var skinOrientationMask: UIInterfaceOrientationMask {
        guard let skin = skinSession?.overlay ?? initialSkinOverlay, skin.hasSkin else { return .landscape }
        let hidden = skinSession?.hiddenByController ?? (router.map { $0.hideWithController && $0.controllerCount > 0 } ?? false)
        return hidden ? .allButUpsideDown : skin.supportedOrientationMask
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { skinOrientationMask }

    private func syncSkinOrientation() {
        guard hasSkin, !closing, presentingViewController != nil, !isBeingDismissed else { return }
        let mask = skinOrientationMask
        if MeloNXOrientationGameMask() != mask {
            MeloNXOrientationSetGameMask(mask)
            if #available(iOS 16.0, *) { setNeedsUpdateOfSupportedInterfaceOrientations() }
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func loadView() {
        view = UIView(); view.backgroundColor = .black
        surface.backgroundColor = .black
        surface.metalLayer.device = MTLCreateSystemDefaultDevice()
        surface.metalLayer.pixelFormat = .bgra8Unorm
        surface.metalLayer.framebufferOnly = true
        surface.metalLayer.isOpaque = true
        surface.metalLayer.firstPresentation = { [weak self] in
            guard let self, !self.closing else { return }
            self.ready = true; self.spinner.stopAnimating()
            self.applyPause(); self.applyPresentTarget(); self.firstFrame()
        }
        surface.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(surface)
        surfaceFill = [surface.leadingAnchor.constraint(equalTo:view.leadingAnchor),surface.trailingAnchor.constraint(equalTo:view.trailingAnchor),surface.topAnchor.constraint(equalTo:view.topAnchor),surface.bottomAnchor.constraint(equalTo:view.bottomAnchor)]
        NSLayoutConstraint.activate(surfaceFill)
        spinner.color = .white; spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo:view.centerXAnchor),spinner.centerYAnchor.constraint(equalTo:view.centerYAnchor)])
        spinner.startAnimating()
        menuButton.setImage(UIImage(systemName:"ellipsis.circle.fill"),for:.normal)
        menuButton.tintColor = .white; menuButton.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        menuButton.layer.cornerRadius = 22; menuButton.accessibilityLabel = MeloNXText("Menu")
        menuButton.translatesAutoresizingMaskIntoConstraints = false
        menuButton.addTarget(self,action:#selector(showMenu),for:.touchUpInside)
        view.addSubview(menuButton)
        NSLayoutConstraint.activate([menuButton.widthAnchor.constraint(equalToConstant:44),menuButton.heightAnchor.constraint(equalToConstant:44),menuButton.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:8),menuButton.trailingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.trailingAnchor,constant:-8)])
        let graph = MeloNXMemoryGraph()
        graph.numberLocale = Locale(identifier:MeloNXStrings.canonical(MeloNXStrings.locale))
        graph.sample = { [weak self] in
            var values = MeloNXMemoryGraph.processSample()
            for (key,value) in MeloNXMemoryLease.shared.snapshot() { values[key] = value }
            for (key,value) in self?.runtime?.memorySnapshot() ?? [:] { values[key] = value }
            if let self, let runtime = self.runtime, let generation = self.generation, !self.closing {
                for (key,value) in Self.sanitizedPerformanceSnapshot(runtime:runtime,generation:generation) { values[key] = value }
            }
            return values
        }
        graph.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(graph); memoryGraph = graph
        NSLayoutConstraint.activate([
            graph.leadingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.leadingAnchor,constant:8),
            graph.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:8),
            graph.widthAnchor.constraint(equalToConstant:MeloNXMemoryGraph.barSize.width),
            graph.heightAnchor.constraint(equalToConstant:MeloNXMemoryGraph.barSize.height)
        ])
        #if canImport(rewind_translation)
        let hud = RBPerformanceHudView(frame:.zero)
        hud.engineName = "MeloNX"
        hud.localeIdentifier = MeloNXStrings.canonical(MeloNXStrings.locale)
        hud.accessibilityIdentifier = "melonx.performance.hud"
        hud.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hud)
        perfHud = hud
        NSLayoutConstraint.activate([
            hud.leadingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.leadingAnchor,constant:8),
            hud.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor,constant:8),
            hud.widthAnchor.constraint(equalToConstant:264),
            hud.heightAnchor.constraint(equalToConstant:102)
        ])
        #endif
        updateMemoryGraph()
        #if canImport(rewind_translation)
        let gameName = game.deletingPathExtension().lastPathComponent
        let trSession = RBTranslationSwiftSession(
            engineId: "melonx",
            gameId: titleID ?? gameName,
            gameTitle: gameName,
            locale: MeloNXStrings.locale,
            overlayContainer: view,
            renderViewProvider: { [weak self] in self?.surface },
            screenDescriptorsProvider: nil
        )
        translationSession = trSession
        surface.metalLayer.translationWantsFrame = { [weak trSession] in trSession?.wantsFrameNow() ?? false }
        surface.metalLayer.translationFrameTap = { [weak trSession] texture in
            guard let trSession, trSession.wantsFrameNow() else { return }
            trSession.submitMetalTexture(texture, verticallyFlipped: false, screens: nil)
        }
        #endif
        for (name, reason, pause) in [(UIApplication.willResignActiveNotification,"application",true),
                                      (UIApplication.didBecomeActiveNotification,"application",false),
                                      (UIApplication.didEnterBackgroundNotification,"background",true),
                                      (UIApplication.willEnterForegroundNotification,"background",false)] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                guard let self, !self.closing else { return }
                if name == UIApplication.didEnterBackgroundNotification {
                    self.beginBackgroundDrainTask()
                } else if name == UIApplication.willEnterForegroundNotification || name == UIApplication.didBecomeActiveNotification {
                    self.endBackgroundDrainTask()
                }
                if name == UIApplication.didBecomeActiveNotification { self.pauseReasons.remove("background") }
                self.setPause(reason,enabled:pause); self.updateMemoryGraph()
            })
        }
        for (name, reason, pause) in [(UIScene.willDeactivateNotification,"application",true),
                                      (UIScene.didActivateNotification,"application",false),
                                      (UIScene.didEnterBackgroundNotification,"background",true),
                                      (UIScene.willEnterForegroundNotification,"background",false)] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { [weak self] event in
                guard let self, !self.closing,
                      let scene = event.object as? UIScene,
                      let myScene = self.view.window?.windowScene,
                      scene === myScene else { return }
                if name == UIScene.didEnterBackgroundNotification {
                    self.beginBackgroundDrainTask()
                } else if name == UIScene.willEnterForegroundNotification || name == UIScene.didActivateNotification {
                    self.endBackgroundDrainTask()
                }
                if name == UIScene.didActivateNotification { self.pauseReasons.remove("background") }
                self.setPause(reason,enabled:pause); self.updateMemoryGraph()
            })
        }
        // One app.log line per transition, appended before the handler returns
        // (MeloNXLaunchJournal.persist). A journal ending after
        // "didEnterBackground" ended in the background (suspension, then a
        // system kill); one ending while active, with no such line, did not.
        // The detail is "memory <footprint>/<headroom>/<device %>/<donors>": the
        // journal's secret scrubber replaces any detail that starts with a
        // key=value entry ("mem=..." read "[redacted key entry]" in build 586).
        for (name, event) in [(UIApplication.willResignActiveNotification,"willResignActive"),
                              (UIApplication.didEnterBackgroundNotification,"didEnterBackground"),
                              (UIApplication.willEnterForegroundNotification,"willEnterForeground"),
                              (UIApplication.didBecomeActiveNotification,"didBecomeActive"),
                              (UIApplication.didReceiveMemoryWarningNotification,"memoryWarning")] {
            observers.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main) { [weak self] _ in
                guard let self, !self.closing else { return }
                MeloNXLaunchJournal.record("lifecycle",event,detail:"memory " + MeloNXMetalSessionViewController.memoryField())
                if name == UIApplication.didReceiveMemoryWarningNotification {
                    DispatchQueue.global(qos: .utility).async {
                        Self.applyDirectSsdNoCacheToOpenGameFiles()
                    }
                }
            })
        }
        // Screen recording, mirroring or AirPlay of this screen (isCaptured):
        // one line per change of the game window's screen and one at session
        // start, so a recording the player could not save can be matched with
        // the capture state. Another screen's change is not journaled.
        observers.append(NotificationCenter.default.addObserver(forName:UIScreen.capturedDidChangeNotification,object:nil,queue:.main) { [weak self] event in
            self?.recordCapture(event.object as? UIScreen)
        })
    }
    private func recordCapture(_ changed: UIScreen?) {
        guard let screen = view.window?.windowScene?.screen ?? changed, changed == nil || changed === screen else { return }
        MeloNXLaunchJournal.record("lifecycle",screen.isCaptured ? "captured" : "notCaptured",detail:"memory " + Self.memoryField())
    }

    private func installControls(generation: Int64) {
        self.generation = generation
        MeloNXStdioCapture.bindGeneration(generation,context:diagnosticContext)
        guard let runtime else { return }
        startPerfJournal(runtime:runtime,generation:generation)
        // The Switch keyboard, inline text and amiibo names (standalone AlertHandlers).
        MeloNXTextInput.shared.attach(register:runtime.registerCallback,invoke:runtime.invokeCallback,presenter:self)
        let router = MeloNXInputRouter(runtime:runtime,generation:generation,game:game,titleID:titleID)
        self.router = router
        router.onMenu = { [weak self] in self?.showMenu() }
        router.onOverlayVisibilityChanged = { [weak self] in
            self?.skinSession?.sync()
            self?.syncTouchOverlayVisibility()
        }
        refreshControls()
        if let skin = MeloNXSkinSession(game:game,preloadedOverlay:initialSkinOverlay,router:router,host:view,surface:surface,surfaceFill:surfaceFill,menuButton:menuButton,menu:{ [weak self] in self?.showMenu() }) {
            initialSkinOverlay = nil
            skin.controlsView = { [weak self] in self?.controls?.view }
            skin.interactive = { [weak self] in guard let self else { return false }; return self.presentedViewController == nil && !self.closing && self.pauseReasons.isEmpty }
            skin.orientationChanged = { [weak self] in self?.syncSkinOrientation() }
            skinSession = skin; skin.sync()
        }
        syncTouchOverlayVisibility()
        let sceneState = view.window?.windowScene?.activationState
        let appState = UIApplication.shared.applicationState
        if sceneState == .background || appState == .background {
            pauseReasons.insert("background")
            pauseReasons.insert("application")
        } else if (sceneState != nil && sceneState != .foregroundActive) || appState != .active {
            pauseReasons.insert("application")
            pauseReasons.remove("background")
        } else {
            pauseReasons.remove("application")
            pauseReasons.remove("background")
        }
        lastAppliedPaused = nil
        applyPause()
    }
    // One "[MeloNX:perf]" line per second in app.log (MeloNXPerfJournal).
    private func startPerfJournal(runtime: MeloNXRuntimeAPI, generation: Int64) {
        guard perf == nil, let path = MeloNXStdioCapture.journalPath else { return }
        let layer = surface.metalLayer
        let preferMetal = (settings["graphicsBackend"] as? String)?.lowercased() == "metal"
        let telemetryBackend = preferMetal ? "metal_native" : (runtime.moltenVk == 1 ? "vulkan_moltenvk_standalone" : "vulkan_moltenvk")
        let journal = MeloNXPerfJournal(path:path,context:MeloNXStdioCapture.context(generation:generation),
            profileOnlyWhenCool:isHogwarts && MeloNXLiveCapture.preferred.isEmpty,
            liveTelemetryBackend:telemetryBackend,
            liveTelemetryTitleId:titleID ?? game.deletingPathExtension().lastPathComponent,
            liveTelemetryTitleName:game.deletingPathExtension().lastPathComponent,
            liveTelemetryEngineGeneration:generation,
            fps:{ Self.sanitizedPerformanceSnapshot(runtime:runtime,generation:generation) },
            presentation:{ layer.presentation() },
            audio:{ runtime.audioPacing() },
            memory:{ MeloNXMetalSessionViewController.memoryField() })
        perf = journal
        journal.start()
        // Freeze records and the optional live copy to a computer (MeloNXLiveCapture.swift): this session's, until it ends.
        MeloNXLiveCapture.shared.start(path:path, context:MeloNXStdioCapture.context(generation:generation), conserveLocalPower:isHogwarts, owner:ObjectIdentifier(self))
    }
    // "footprint MiB/headroom MiB/device %/donors": phys_footprint, the
    // headroom to this process's jetsam limit (os_proc_available_memory), the
    // share of device RAM iOS reports available (kern.memorystatus_level, the
    // .NET GC's memory load; -1 if unreadable) and live RamDonor processes.
    // Headroom near 0 is this process's limit; device % near 0 with headroom
    // left is system-wide pressure; a donor count drop is a donor killed.
    private static func sanitizedPerformanceSnapshot(runtime: MeloNXRuntimeAPI, generation: Int64) -> [String:Any] {
        var snapshot = runtime.performanceSnapshot(generation:generation)
        guard !snapshot.isEmpty else { return snapshot }
        let rawFps = snapshot["gameFps"] as? Double ?? 0
        let safeFps = (rawFps.isFinite && rawFps > 0) ? rawFps : 0
        let rawFrameMs = snapshot["gameFrameTimeMs"] as? Double ?? 0
        let safeFrameMs = (safeFps > 0 && rawFrameMs.isFinite && rawFrameMs > 0 && rawFrameMs <= 60_000) ? rawFrameMs : 0
        snapshot["gameFps"] = safeFps
        snapshot["gameFrameTimeMs"] = safeFrameMs
        return snapshot
    }

    static func memoryField() -> String {
        let memory = MeloNXMemorySnapshot() as? [String:Any] ?? [:]
        func mib(_ key: String) -> String { (memory[key] as? NSNumber).map { String($0.uint64Value >> 20) } ?? "-" }
        var level: Int32 = -1
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_level", &level, &size, nil, 0) != 0 { level = -1 }
        return "\(mib("footprintBytes"))/\(mib("availableBytes"))/\(level)/\(MLXRamDonor.sharedIfExists?.liveDonorCount ?? 0)"
    }
    private func refreshControls() {
        guard let router else { return }
        if let controls {
            controls.willMove(toParent:nil); controls.view.removeFromSuperview(); controls.removeFromParent()
        }
        let child = UIHostingController(rootView:AnyView(MeloNXTouchOverlay(router:router)))
        child.view.backgroundColor = .clear; child.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(child); view.insertSubview(child.view,belowSubview:menuButton)
        NSLayoutConstraint.activate([child.view.leadingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.leadingAnchor),child.view.trailingAnchor.constraint(equalTo:view.safeAreaLayoutGuide.trailingAnchor),child.view.topAnchor.constraint(equalTo:view.safeAreaLayoutGuide.topAnchor),child.view.bottomAnchor.constraint(equalTo:view.safeAreaLayoutGuide.bottomAnchor)])
        child.didMove(toParent:self); controls = child
        skinSession?.sync()
        syncTouchOverlayVisibility()
    }
    private func syncTouchOverlayVisibility() {
        let hiddenByController = router.map { $0.hideWithController && $0.controllerCount > 0 } ?? false
        let skinShown = skinSession?.shown == true
        let hideTouchControls = skinShown || hiddenByController
        controls?.view.isHidden = hideTouchControls
        controls?.view.isUserInteractionEnabled = !hideTouchControls
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true; updateMemoryGraph(); updateProMotionDisplayLink()
        syncSkinOrientation()
        if #available(iOS 16.0, *), hasSkin { setNeedsUpdateOfSupportedInterfaceOrientations() }
        guard !started else { return }; started = true
        if closing {
            dismiss(animated:false) { [finished] in
                MeloNXOrientationSetGameMask(UIInterfaceOrientationMask(rawValue: 0))
                finished(.success(()))
            }
            return
        }
        recordCapture(nil)
        surface.layoutIfNeeded()
        let size = surface.metalLayer.drawableSize
        // As in standalone MeloNX: no auto-lock while a game runs, and the
        // process's stderr (MoltenVK's reports) goes to the journal.
        UIApplication.shared.isIdleTimerDisabled = true
        MeloNXStdioCapture.begin()
        // Heap attribution intercepts malloc/free across the process (global os_unfair_lock + backtrace walk);
        // keep disabled on Hogwarts even during Live Capture to avoid locking threads on streaming allocations.
        if !isHogwarts {
            MeloNXHeapSample.shared.begin(path:MeloNXStdioCapture.journalPath,context:MeloNXStdioCapture.sessionContext)
        }
        do {
            try host.start(game:game,locale:locale,
                width:Int32(max(1,min(16384,size.width))),height:Int32(max(1,min(16384,size.height))),
                surface:surface.metalLayer,pointer:Unmanaged.passUnretained(surface.metalLayer).toOpaque(),
                prepared:{ [weak self] id in self?.installControls(generation:id) },beforeRun:beforeRun) { [weak self, finished] result in
                    self?.perf?.stop(); self?.perf = nil
                    if let self { MeloNXLiveCapture.shared.stop(owner:ObjectIdentifier(self)) }
                    MeloNXHeapSample.shared.end()
                    MeloNXStdioCapture.end(); UIApplication.shared.isIdleTimerDisabled = false
                    self?.skinSession?.close(); self?.skinSession = nil; self?.initialSkinOverlay = nil
                    self?.router?.close(); MeloNXTextInput.shared.detach(self); self?.closing = true; self?.updateMemoryGraph()
                    if let self {
                        #if canImport(rewind_translation)
                        self.perfHudTimer?.cancel()
                        self.perfHudTimer = nil
                        self.perfHud?.removeFromSuperview()
                        self.perfHud = nil
                        #endif
                        self.memoryGraph?.setSampling(false)
                        self.memoryGraph?.removeFromSuperview()
                        self.memoryGraph = nil
                        if let controls = self.controls {
                            controls.willMove(toParent:nil)
                            controls.view.removeFromSuperview()
                            controls.removeFromParent()
                            self.controls = nil
                        }
                        self.router = nil
                        if !self.host.isSessionActive {
                            // Drop CAMetalLayer drawables (~87 MiB IOSurfaces) once the native session has fully stopped.
                            self.surface.metalLayer.firstPresentation = nil
                            self.surface.metalLayer.drawableSize = .zero
                            self.surface.metalLayer.device = nil
                        }
                    }
                    DispatchQueue.main.async { [weak self] in self?.stopDirectSsdSweeper() }
                    if let self, let presenter = self.presentingViewController {
                        presenter.dismiss(animated:false) {
                            MeloNXOrientationSetGameMask(UIInterfaceOrientationMask(rawValue: 0))
                            finished(result)
                        }
                    } else {
                        MeloNXOrientationSetGameMask(UIInterfaceOrientationMask(rawValue: 0))
                        finished(result)
                    }
                }
            startDirectSsdSweeper()
        } catch {
            MeloNXHeapSample.shared.end()
            MeloNXStdioCapture.end(); UIApplication.shared.isIdleTimerDisabled = false
            let failure = error as? MeloNXHostError ?? .load(String(describing:error))
            dismiss(animated:false) { [finished] in
                MeloNXOrientationSetGameMask(UIInterfaceOrientationMask(rawValue: 0))
                finished(.failure(failure))
            }
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.view.setNeedsLayout()
            self.view.layoutIfNeeded()
            self.skinSession?.layout()
            self.applyPresentTarget()
            #if canImport(rewind_translation)
            self.translationSession?.setNeedsLayoutUpdate()
            #endif
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        skinSession?.layout()
        applyPresentTarget()
        #if canImport(rewind_translation)
        translationSession?.setNeedsLayoutUpdate()
        #endif
    }
    // Standalone MeloNX sends its screen's maximum rate on every layout; a player
    // target FPS caps presentation live and maps to vsyncFps on the next launch.
    private func updateProMotionDisplayLink() {
        let maxHz = view.window?.windowScene?.screen.maximumFramesPerSecond ?? 0
        let wantHighHz = visible && !closing && pauseReasons.isEmpty && maxHz >= 100
        if wantHighHz {
            if proMotionLink == nil {
                let link = CADisplayLink(target: MeloNXProMotionProxy(), selector: #selector(MeloNXProMotionProxy.tick))
                if #available(iOS 15.0, *) {
                    link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
                }
                link.add(to: .main, forMode: .common)
                proMotionLink = link
            }
            proMotionLink?.isPaused = false
        } else {
            proMotionLink?.invalidate()
            proMotionLink = nil
        }
    }

    private func applyPresentTarget() {
        updateProMotionDisplayLink()
        guard let runtime, let generation, !closing, let screen = view.window?.windowScene?.screen else { return }
        let maxHz = max(1, screen.maximumFramesPerSecond)
        let requested = (settings["targetFps"] as? NSNumber)?.intValue ?? 0
        let target = requested > 0 ? min(requested, maxHz) : maxHz
        _ = runtime.setPresentTargetFps(Int32(target), generation: generation)
    }

    private func setPause(_ reason: String, enabled: Bool) {
        if enabled { pauseReasons.insert(reason) } else { pauseReasons.remove(reason) }
        applyPause()
    }
    private func applyPause() {
        let paused = !pauseReasons.isEmpty
        let changed = lastAppliedPaused != paused
        lastAppliedPaused = paused
        perf?.setPaused(!pauseReasons.isEmpty)
        MeloNXLiveCapture.shared.setPaused(!pauseReasons.isEmpty)
        if changed { surface.metalLayer.restartPacing() }
        updateProMotionDisplayLink()
        #if canImport(rewind_translation)
        translationSession?.setPaused(paused)
        #endif
        router?.suspend(paused)
        if let skinSession, !paused {
            // A menu action can run while its sheet is still being dismissed: the
            // skin is synced again once the sheet has gone (MeloNXSkinInteraction.h),
            // so its touches answer the first contact after the menu.
            MLXSkinInteraction.syncNowAnd(whenUncovered:self,
                stillWanted:{ [weak self, weak skinSession] in
                    guard let self, let skinSession, self.skinSession === skinSession else { return false }
                    return !self.closing && self.pauseReasons.isEmpty
                },
                sync:{ [weak skinSession] in skinSession?.sync() })
        } else {
            skinSession?.sync()
        }
        if changed || generation != nil { host.setPaused(!pauseReasons.isEmpty) }
    }
    private func presentGamepadMenu(_ controller: UIViewController, onClose: (() -> Void)? = nil) {
        present(controller, animated: true)
        #if canImport(rewind_translation)
        _ = RBMenuGamepadNavigator.attach(toMenuRoot: controller, onRequestClose: onClose)
        #endif
    }

    // The computer that receives the performance journal while the game runs (tools/melonx/live_capture.py prints the
    // address to enter). Private IPv4 addresses only; empty turns the copy off. The journal files stay complete either way.
    private func showLiveCapture(from presenter: UIViewController? = nil, onUpdated: (() -> Void)? = nil) {
        let hostPresenter = presenter ?? self
        let alert = UIAlertController(title:MeloNXText("Live capture"),
            message:MeloNXText("Address of the computer running live_capture.py, for example 192.168.1.20:47800. Empty: off."),preferredStyle:.alert)
        alert.overrideUserInterfaceStyle = .dark
        alert.addTextField { field in
            field.text = MeloNXLiveCapture.preferred
            field.placeholder = "192.168.1.20:47800"
            field.keyboardType = .numbersAndPunctuation
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title:MeloNXText("Cancel"),style:.cancel) { [weak self] _ in
            if presenter == nil { self?.setPause("menu",enabled:false) }
        })
        alert.addAction(UIAlertAction(title:MeloNXText("Done"),style:.default) { [weak self, weak alert] _ in
            let text = alert?.textFields?.first?.text ?? ""
            MeloNXLiveCapture.preferred = text
            if !text.trimmingCharacters(in:.whitespaces).isEmpty && MeloNXLiveCapture.preferred.isEmpty {
                let refused = UIAlertController(title:MeloNXText("Not a private IPv4 address."),message:nil,preferredStyle:.alert)
                refused.overrideUserInterfaceStyle = .dark
                refused.addAction(UIAlertAction(title:MeloNXText("Done"),style:.default) { [weak self] _ in
                    if presenter == nil { self?.setPause("menu",enabled:false) }
                    onUpdated?()
                })
                if presenter != nil { hostPresenter.present(refused, animated: true) }
                else { self?.presentGamepadMenu(refused) }
                return
            }
            MeloNXLiveCapture.shared.restart()
            if presenter == nil { self?.setPause("menu",enabled:false) }
            onUpdated?()
        })
        if presenter != nil { hostPresenter.present(alert, animated: true) }
        else { presentGamepadMenu(alert) }
    }

    @objc private func showMenu() {
        guard presentedViewController == nil, !closing, !saving else { return }
        setPause("menu",enabled:true)
        let gameTitle = game.deletingPathExtension().lastPathComponent
        let maxHz = max(1, view.window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
        let validTitleID = titleID.map { $0.range(of: "^[0-9a-fA-F]{16}$", options: .regularExpression) != nil } ?? false
        let dismissAndResume: () -> Void = { [weak self] in
            guard let self else { return }
            if let nav = self.activeMenuNav {
                nav.markIntentionalDismiss()
                self.activeMenuNav = nil
                #if canImport(rewind_translation)
                RBMenuGamepadNavigator.detach(fromMenuRoot: nav)
                #endif
                nav.dismiss(animated: true) { [weak self] in
                    self?.setPause("menu", enabled: false)
                }
            } else {
                self.setPause("menu", enabled: false)
            }
        }
        let dismissForChild: (@escaping () -> Void) -> Void = { [weak self] after in
            guard let self else { return }
            if let nav = self.activeMenuNav {
                nav.markIntentionalDismiss()
                self.activeMenuNav = nil
                #if canImport(rewind_translation)
                RBMenuGamepadNavigator.detach(fromMenuRoot: nav)
                #endif
                nav.dismiss(animated: true) {
                    after()
                }
            } else {
                after()
            }
        }
        #if canImport(rewind_translation)
        let trTitle = translationSession != nil ? RBTranslationBridgeFacade.menuTitle(locale: MeloNXStrings.locale) : nil
        let trSummaryProvider: (() -> String?)? = translationSession != nil ? { [weak self] in
            guard let self else { return nil }
            let key = self.titleID ?? self.game.deletingPathExtension().lastPathComponent
            return RBTranslationBridgeFacade.menuSummary(gameId: key, locale: MeloNXStrings.locale)
        } : nil
        let trFactory: (@MainActor () -> UIViewController?)? = translationSession.map { trSession in
            { [weak trSession] in
                guard let trSession else { return nil }
                return trSession.makeSettingsViewController(onDismiss: nil, onCloseAndResume: {
                    dismissAndResume()
                })
            }
        }
        #else
        let trTitle: String? = nil
        let trSummaryProvider: (() -> String?)? = nil
        let trFactory: (@MainActor () -> UIViewController?)? = nil
        #endif
        let context = MeloNXSessionMenuContext(
            gameTitle: gameTitle,
            titleID: titleID,
            gamePath: game.path,
            isHogwarts: isHogwarts,
            isReady: ready,
            screenMaxFps: maxHz,
            locale: MeloNXStrings.locale,
            hasValidTitleID: validTitleID,
            readSettings: { [weak self] in self?.settings ?? [:] },
            saveOption: { [weak self] key, value, done in
                guard let self else { done(false); return }
                self.saveOptions([key: value], completion: done)
            },
            saveOptions: { [weak self] updates, done in
                guard let self else { done(false); return }
                self.saveOptions(updates, completion: done)
            },
            readMemoryStatusLines: { Self.memoryStatusLines() },
            readEmulationPriority: { (MeloNXEmulationPriority.preferred, MeloNXEmulationPriority.applied ?? 0) },
            setEmulationPriority: { choice in
                let applied = MeloNXEmulationPriority.applied ?? 0
                MeloNXEmulationPriority.preferred = choice
                MeloNXLaunchJournal.record("session","emulationPriorityPreference",code:Int64(choice),detail:"Next game: " + Self.priorityNames[Int(choice)])
                return choice != applied
            },
            readLiveCaptureTarget: { MeloNXLiveCapture.preferred },
            openLiveCapture: { [weak self] presenter, onUpdated in
                self?.showLiveCapture(from: presenter, onUpdated: onUpdated)
            },
            hasRouter: { [weak self] in self?.router != nil },
            connectedControllerNames: { [weak self] in
                self?.router?.controllers.compactMap { $0.vendorName ?? $0.productCategory } ?? []
            },
            readHideTouchWithController: { [weak self] in self?.router?.hideWithController ?? true },
            setHideTouchWithController: { [weak self] hide in self?.router?.hideWithController = hide },
            readStickButtons: { Self.stickButtons },
            setStickButtons: { [weak self] enabled in
                Self.stickButtons = enabled
                self?.refreshControls()
            },
            openTouchEditor: { dismissForChild { [weak self] in self?.editLayout() } },
            openControllerMapping: { dismissForChild { [weak self] in self?.editMapping() } },
            readSkinChoices: { [weak self] in self?.readSwitchSkinChoices() ?? [] },
            applySkinChoice: { [weak self] skinId in self?.applySwitchSkinChoice(skinId) ?? false },
            translationTitle: trTitle,
            readTranslationSummary: trSummaryProvider,
            makeTranslationSettings: trFactory,
            invokeBridge: bridgeInvoke,
            resumeGame: dismissAndResume,
            quitGame: { dismissForChild { [weak self] in self?.requestClose() } }
        )
        let root = MeloNXSessionMenuController(context: context)
        let nav = MeloNXSessionNavigationController(rootViewController: root)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        nav.onInteractiveDismiss = { [weak self] in
            self?.activeMenuNav = nil
            self?.setPause("menu", enabled: false)
        }
        nav.presentationController?.delegate = nav
        activeMenuNav = nav
        presentGamepadMenu(nav, onClose: dismissAndResume)
    }
    private func updateMemoryGraph() {
        let enabled = settings["showRamGraph"] as? Bool ?? true
        let active = enabled && visible && !closing && !pauseReasons.contains("background") && UIApplication.shared.applicationState == .active
        #if canImport(rewind_translation)
        memoryGraph?.isHidden = true
        memoryGraph?.setSampling(false)
        perfHud?.isHidden = !enabled
        updatePerfHudSampling(active)
        #else
        memoryGraph?.isHidden = !enabled
        memoryGraph?.setSampling(active)
        #endif
    }
    #if canImport(rewind_translation)
    private func updatePerfHudSampling(_ active: Bool) {
        if !active {
            perfHudTimer?.cancel()
            perfHudTimer = nil
            lastHudCpuSample = nil
            if !(settings["showRamGraph"] as? Bool ?? true) {
                perfHud?.reset()
                gpuDvfsEstimator.reset()
            }
            return
        }
        guard perfHudTimer == nil else { return }
        lastHudCpuSample = nil
        let sampleRuntime = self.runtime
        let procCount = max(1, ProcessInfo.processInfo.processorCount)
        let localeId = MeloNXStrings.canonical(MeloNXStrings.locale)
        let preferMetal = (settings["graphicsBackend"] as? String)?.lowercased() == "metal"
        let parseScale: ([String: Any]) -> String? = { cfg in
            let raw = cfg["resolutionScale"] ?? cfg["resScale"]
            let val: Double?
            if let num = raw as? NSNumber {
                val = num.doubleValue
            } else if let str = raw as? String {
                val = Double(str)
            } else {
                val = nil
            }
            guard let s = val, s.isFinite && s > 0 else { return nil }
            if abs(s.rounded() - s) < 0.01 { return "\(Int(s.rounded()))×" }
            return String(format: "%.2g×", s)
        }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            var values = MeloNXMemoryGraph.processSample()
            for (key, value) in MeloNXMemoryLease.shared.snapshot() { values[key] = value }
            for (key, value) in sampleRuntime?.memorySnapshot() ?? [:] { values[key] = value }
            let now = CACurrentMediaTime()
            let cpuSec = RBPerformanceHudView.processCpuSeconds()
            DispatchQueue.main.async { [weak self] in
                guard let self, let hud = self.perfHud, !hud.isHidden, !self.closing else { return }
                let snap = RBPerformanceHudSnapshot()
                snap.engineName = "MeloNX"
                snap.localeIdentifier = localeId
                snap.resolutionText = parseScale(self.settings)
                snap.cpuModeText = "JIT"
                let mvk = sampleRuntime?.moltenVk == 1
                snap.graphicsApiText = preferMetal ? "MTL" : (mvk ? "MVK" : "VK")
                if let gen = self.generation, let runtime = self.runtime {
                    let perfMap = Self.sanitizedPerformanceSnapshot(runtime: runtime, generation: gen)
                    if let fpsNum = perfMap["gameFps"] as? NSNumber {
                        let fpsVal = fpsNum.doubleValue
                        if fpsVal.isFinite && fpsVal >= 0 { snap.fps = fpsVal }
                    }
                    if let frameNum = perfMap["gameFrameTimeMs"] as? NSNumber {
                        let ms = frameNum.doubleValue
                        if ms.isFinite && ms > 0 {
                            snap.frameMs = ms
                            hud.recordFrameTimeMs(ms)
                        }
                    }
                }
                if preferMetal, self.generation != nil, let timing = MeloNXLiveGpuTimingBridge.query() {
                    if timing.gpuMs.isFinite && timing.gpuMs > 0 {
                        snap.gpuMs = timing.gpuMs
                        if timing.presentGpuMs.isFinite && timing.presentGpuMs > 0 && snap.fps >= 5.0 {
                            self.gpuDvfsEstimator.recordReferencePassMs(timing.presentGpuMs,
                                                                        configKey: timing.configKey)
                            snap.gpuEffectiveMaxClockMs = self.gpuDvfsEstimator.effectiveGpuMs(
                                forRawGpuMs: timing.gpuMs,
                                referenceMs: timing.presentGpuMs
                            )
                        }
                    }
                }
                if let prev = self.lastHudCpuSample, now > prev.time, cpuSec >= prev.seconds {
                    let pct = ((cpuSec - prev.seconds) / ((now - prev.time) * Double(procCount))) * 100.0
                    if pct.isFinite && pct >= 0 { snap.cpuPercent = min(pct, 100.0) }
                }
                self.lastHudCpuSample = (now, cpuSec)
                if let fp = (values["footprintBytes"] as? NSNumber)?.uint64Value, fp > 0 {
                    snap.ramMb = Double(fp) / (1024.0 * 1024.0)
                }
                if let donor = (values["donorUsedBytes"] as? NSNumber)?.uint64Value, donor > 0 {
                    let go = Double(donor) / 1e9
                    let unit = MeloNXText("GB")
                    snap.secondarySystemText = String(format: "Donor %.2f %@", go, unit)
                    snap.highlightSecondarySystem = true
                }
                snap.thermalState = ProcessInfo.processInfo.thermalState.rawValue
                hud.update(with: snap)
            }
        }
        perfHudTimer = timer
        timer.resume()
    }
    #endif
    private func saveOptions(_ updates: [String: Any], completion: @escaping (Bool) -> Void) {
        guard !closing, !saving else { completion(false); return }
        let previous = settings
        var updated = settings
        for (key, value) in updates { updated[key] = value }
        let oldAspect = (previous["aspectRatio"] as? NSNumber)?.int32Value ?? 1
        if let aspect = updates["aspectRatio"] as? Int {
            guard let generation,
                  runtime?.setAspectRatio(Int32(aspect), generation: generation) == true else {
                completion(false); return
            }
        }
        saving = true
        saveSettings(updated) { [weak self] success in
            guard let self else { completion(false); return }
            self.saving = false
            guard !self.closing else { completion(false); return }
            if success {
                self.settings = updated
                if updates["showRamGraph"] != nil { self.updateMemoryGraph() }
                if updates["targetFps"] != nil { self.applyPresentTarget() }
                completion(true)
            } else {
                if updates["aspectRatio"] != nil, let generation = self.generation {
                    _ = self.runtime?.setAspectRatio(oldAspect, generation: generation)
                }
                completion(false)
            }
        }
    }
    private static let priorityNames = ["High (RewindBox)","Default (MeloNX app)"] // by choice
    private static func memoryStatusLines() -> [(title: String, value: String)] {
        let access = MeloNXMemoryEntitlements()
        let state = MeloNXText(access["increasedMemoryLimit"] as? Bool == true ? "Granted" : "Unavailable")
        let donorState = MeloNXMemoryLease.shared.snapshot()["donorState"] as? String ?? "unavailable"
        return [
            (MeloNXText("Extended memory"), state),
            ("RamDonor", MeloNXText("Donor " + donorState)),
            (MeloNXText("Memory status"), Self.memoryField() + " MiB"),
        ]
    }
    private static func isValidSkinId(_ ident: String) -> Bool {
        guard !ident.isEmpty, ident.count <= 128, ident != "default" else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
        return ident.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
    private func readSwitchSkinChoices() -> [MeloNXSkinChoice] {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return [] }
        let libretro = docs.appendingPathComponent("Libretro")
        let selectionURL = libretro.appendingPathComponent("Config/Frontend/switch.json")
        let selection = (try? Data(contentsOf: selectionURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        let gameKey = game.lastPathComponent
        func selectedFor(_ orientation: String) -> String? {
            let key = "skin." + orientation
            var value: Any?
            if let games = selection["games"] as? [String: Any],
               let scope = games[gameKey] as? [String: Any] {
                value = scope[key]
            }
            if value == nil, let console = selection["console"] as? [String: Any] {
                value = console[key]
            }
            guard let id = value as? String, Self.isValidSkinId(id) else { return nil }
            return id
        }
        let activePortrait = selectedFor("portrait")
        let activeLandscape = selectedFor("landscape")
        let activeId = activeLandscape ?? activePortrait
        let skinsDir = libretro.appendingPathComponent("Skins")
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: skinsDir.path)) ?? []).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        var entries: [MeloNXSkinChoice] = []
        for ident in names where Self.isValidSkinId(ident) {
            let infoURL = skinsDir.appendingPathComponent(ident).appendingPathComponent("info.json")
            guard let infoData = try? Data(contentsOf: infoURL),
                  let info = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
                  MeloNXSkinConsoleOfGameType(info["gameTypeIdentifier"] as? String) == "switch" else { continue }
            let reps = (info["representations"] as? [String: Any]) ?? [:]
            var hasPortrait = false, hasLandscape = false
            for dev in ["iphone", "ipad"] {
                guard let byDisp = reps[dev] as? [String: Any] else { continue }
                for disp in ["edgeToEdge", "standard", "splitView"] {
                    guard let byOri = byDisp[disp] as? [String: Any] else { continue }
                    if byOri["portrait"] is [String: Any] { hasPortrait = true }
                    if byOri["landscape"] is [String: Any] { hasLandscape = true }
                }
            }
            guard hasPortrait || hasLandscape else { continue }
            let title = (info["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ident
            let subtitle: String
            if hasPortrait && hasLandscape { subtitle = MeloNXText("Portrait") + " · " + MeloNXText("Landscape") }
            else if hasPortrait { subtitle = MeloNXText("Portrait") }
            else { subtitle = MeloNXText("Landscape") }
            let selected = activeId != nil && (ident == activePortrait || ident == activeLandscape)
            entries.append(MeloNXSkinChoice(id: ident, title: title, subtitle: subtitle, selected: selected,
                                            hasPortrait: hasPortrait, hasLandscape: hasLandscape))
        }
        entries.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        let defaultChoice = MeloNXSkinChoice(
            id: "default",
            title: MeloNXText("Default touch pad"),
            subtitle: "Melo-Controller",
            selected: activeId == nil,
            hasPortrait: true,
            hasLandscape: true
        )
        return [defaultChoice] + entries
    }
    private func applySwitchSkinChoice(_ skinId: String) -> Bool {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let libretro = docs.appendingPathComponent("Libretro")
        let selectionDir = libretro.appendingPathComponent("Config/Frontend")
        let selectionURL = selectionDir.appendingPathComponent("switch.json")
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: selectionDir, withIntermediateDirectories: true)) != nil else { return false }
        var doc = (try? Data(contentsOf: selectionURL)).flatMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        } ?? [:]
        var consoleMap = (doc["console"] as? [String: Any]) ?? [:]
        var gamesMap = (doc["games"] as? [String: Any]) ?? [:]
        let chosen = (!skinId.isEmpty && skinId != "default") ? skinId : "default"
        if chosen == "default" {
            consoleMap["skin.portrait"] = "default"
            consoleMap["skin.landscape"] = "default"
        } else {
            guard Self.isValidSkinId(chosen) else { return false }
            let infoURL = libretro.appendingPathComponent("Skins").appendingPathComponent(chosen).appendingPathComponent("info.json")
            guard let infoData = try? Data(contentsOf: infoURL),
                  let info = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any],
                  MeloNXSkinConsoleOfGameType(info["gameTypeIdentifier"] as? String) == "switch" else { return false }
            let reps = (info["representations"] as? [String: Any]) ?? [:]
            var hasPortrait = false, hasLandscape = false
            for dev in ["iphone", "ipad"] {
                guard let byDisp = reps[dev] as? [String: Any] else { continue }
                for disp in ["edgeToEdge", "standard", "splitView"] {
                    guard let byOri = byDisp[disp] as? [String: Any] else { continue }
                    if byOri["portrait"] is [String: Any] { hasPortrait = true }
                    if byOri["landscape"] is [String: Any] { hasLandscape = true }
                }
            }
            guard hasPortrait || hasLandscape else { return false }
            consoleMap["skin.portrait"] = hasPortrait ? chosen : "default"
            consoleMap["skin.landscape"] = hasLandscape ? chosen : "default"
        }
        let gameKey = game.lastPathComponent
        if var gameEntry = gamesMap[gameKey] as? [String: Any] {
            gameEntry.removeValue(forKey: "skin.portrait")
            gameEntry.removeValue(forKey: "skin.landscape")
            if gameEntry.isEmpty { gamesMap.removeValue(forKey: gameKey) }
            else { gamesMap[gameKey] = gameEntry }
        }
        doc["console"] = consoleMap
        doc["games"] = gamesMap
        guard let out = try? JSONSerialization.data(withJSONObject: doc, options: [.sortedKeys]),
              (try? out.write(to: selectionURL, options: .atomic)) != nil else { return false }
        reloadSkinOverlay()
        return true
    }
    private func reloadSkinOverlay() {
        skinSession?.close()
        skinSession = nil
        initialSkinOverlay = nil
        if surface.translatesAutoresizingMaskIntoConstraints {
            surface.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate(surfaceFill)
        }
        menuButton.isHidden = false
        if let router,
           let skin = MeloNXSkinSession(game: game, router: router, host: view, surface: surface,
                                        surfaceFill: surfaceFill, menuButton: menuButton,
                                        menu: { [weak self] in self?.showMenu() }) {
            skin.controlsView = { [weak self] in self?.controls?.view }
            skin.interactive = { [weak self] in
                guard let self else { return false }
                return self.presentedViewController == nil && !self.closing && self.pauseReasons.isEmpty
            }
            skin.orientationChanged = { [weak self] in self?.syncSkinOrientation() }
            skinSession = skin
            skin.layout()
            skin.sync()
        } else {
            MeloNXOrientationSetGameMask(.landscape)
            if #available(iOS 16.0, *) { setNeedsUpdateOfSupportedInterfaceOrientations() }
        }
        syncTouchOverlayVisibility()
    }
    private func editLayout() {
        guard let router else { setPause("menu",enabled:false); return }
        #if canImport(rewind_translation)
        RBMenuGamepadNavigator.detach(fromMenuRoot: nil)
        #endif
        let editor = MeloNXEditorHost(rootView:AnyView(ControllerView(controller:router,isEditing:true,gameId:router.gameID,gameName:router.gameName)))
        editor.modalPresentationStyle = .overFullScreen; editor.isModalInPresentation = true
        editor.view.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        editor.closed = { [weak self] in self?.refreshControls(); self?.setPause("menu",enabled:false) }
        present(editor,animated:true)
    }
    private func editMapping() {
        guard let router else { setPause("menu",enabled:false); return }
        #if canImport(rewind_translation)
        RBMenuGamepadNavigator.detach(fromMenuRoot: nil)
        #endif
        let editor = MeloNXEditorHost(rootView:AnyView(MeloNXMappingView(router:router)))
        editor.modalPresentationStyle = .fullScreen
        editor.closed = { [weak self] in self?.setPause("menu",enabled:false) }
        present(editor,animated:true)
    }
    private func beginBackgroundDrainTask() {
        endBackgroundDrainTask()
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "MeloNX.GPUDrain") { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.backgroundDrainTask == task else { return }
                self.endBackgroundDrainTask()
            }
        }
        backgroundDrainTask = task
        guard task != .invalid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.backgroundDrainTask == task else { return }
            self.endBackgroundDrainTask()
        }
    }

    private func endBackgroundDrainTask() {
        let task = backgroundDrainTask
        guard task != .invalid else { return }
        backgroundDrainTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    private static func applyDirectSsdNoCacheToOpenGameFiles() {
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for fd in Int32(3)..<Int32(512) {
            let fl = Darwin.fcntl(fd, F_GETFL)
            guard fl >= 0 else { continue }
            let accMode = fl & O_ACCMODE
            guard accMode == O_RDONLY || accMode == O_RDWR else { continue }
            guard Darwin.fcntl(fd, F_GETPATH, &pathBuf) == 0 else { continue }
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let sizeBytes = Int64(st.st_size)
            let path = String(cString: pathBuf).lowercased()
            let isStagesSpill = sizeBytes >= (1 * 1024 * 1024) && path.hasSuffix("stages_v1.bin")
            if accMode == O_RDWR && !isStagesSpill { continue }
            let isGameContainer = sizeBytes >= (4 * 1024 * 1024) &&
                (path.hasSuffix(".nsp") || path.hasSuffix(".xci") || path.hasSuffix(".nca") || path.hasSuffix(".nsz"))
            let isArchiveShard: Bool = {
                guard let r = path.range(of: ".mtlarchive.s", options: .backwards) else { return false }
                let suffix = path[r.upperBound...]
                return !suffix.isEmpty && suffix.allSatisfy { $0.isNumber }
            }()
            let isCacheFile = isStagesSpill || path.hasSuffix(".stages") || (sizeBytes >= (1 * 1024 * 1024) &&
                (path.hasSuffix("guest.data") || path.hasSuffix("shared.data") || path.hasSuffix(".mtlarchive") || isArchiveShard))
            if isGameContainer || isCacheFile {
                _ = Darwin.fcntl(fd, F_NOCACHE, 1)
            }
        }
    }

    private func startDirectSsdSweeper() {
        stopDirectSsdSweeper()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.5, repeating: 5.0, leeway: .seconds(1))
        timer.setEventHandler {
            MeloNXMetalSessionViewController.applyDirectSsdNoCacheToOpenGameFiles()
        }
        ssdSweepTimer = timer
        timer.resume()
    }

    private func stopDirectSsdSweeper() {
        ssdSweepTimer?.cancel()
        ssdSweepTimer = nil
    }

    func requestClose() {
        guard !closing else { return }; closing = true
        stopDirectSsdSweeper()
        proMotionLink?.invalidate()
        proMotionLink = nil
        endBackgroundDrainTask()
        #if canImport(rewind_translation)
        RBMenuGamepadNavigator.detach(fromMenuRoot: nil)
        RBVideoRecordingController.shared().stopIfActive(forEngine: "MeloNX")
        surface.metalLayer.translationWantsFrame = nil
        surface.metalLayer.translationFrameTap = nil
        translationSession?.invalidate()
        translationSession = nil
        #endif
        MeloNXLaunchJournal.record("memory","beforeStop",detail:"Host memory at close request: " + Self.memoryField() + " MiB")
        // A guest thread waiting for text would hold the stop: answer it first.
        router?.close(); MeloNXTextInput.shared.detach(self); host.requestStop(); updateMemoryGraph()
        spinner.startAnimating(); menuButton.isEnabled = false
    }
    func setPaused(_ paused: Bool) { setPause("host",enabled:paused) }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        visible = false; updateMemoryGraph(); updateProMotionDisplayLink()
        if isBeingDismissed || presentingViewController == nil {
            closing = true
            #if canImport(rewind_translation)
            surface.metalLayer.translationFrameTap = nil
            translationSession?.invalidate()
            translationSession = nil
            #endif
        }
        if isBeingDismissed || presentingViewController == nil {
            stopDirectSsdSweeper(); endBackgroundDrainTask(); router?.close(); MeloNXTextInput.shared.detach(self); host.requestStop()
        }
    }
    deinit {
        ssdSweepTimer?.cancel()
        ssdSweepTimer = nil
        #if canImport(rewind_translation)
        perfHudTimer?.cancel()
        perfHudTimer = nil
        #endif
        perf?.stop()
        proMotionLink?.invalidate()
        proMotionLink = nil
        if backgroundDrainTask != .invalid {
            let task = backgroundDrainTask
            backgroundDrainTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
        #if canImport(rewind_translation)
        surface.metalLayer.translationWantsFrame = nil
        surface.metalLayer.translationFrameTap = nil
        translationSession?.invalidate()
        #endif
        MeloNXLiveCapture.shared.stop(owner:ObjectIdentifier(self))
        memoryGraph?.setSampling(false)
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        router?.close(); MeloNXTextInput.shared.detach(self); host.requestStop()
    }
    /// ControllerView's @AppStorage("stickButton"), renamed by vendor_controller.py.
    static let stickButtonsKey = "rewindbox.melonx.stickButton"
    static var stickButtons: Bool {
        get { UserDefaults.standard.bool(forKey:stickButtonsKey) }
        set { UserDefaults.standard.set(newValue,forKey:stickButtonsKey) }
    }
    override var prefersStatusBarHidden: Bool { true }
}
