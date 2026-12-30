import Flutter
import Foundation
import Darwin
import UIKit
import AVFoundation
import CryptoKit
#if canImport(Metal)
import Metal
#endif

public final class MeloNXInternalBridgePlugin: NSObject, FlutterPlugin {
    private let libraryQueue = DispatchQueue(label:"com.neogamelab.neostation.melonx.library",qos:.userInitiated)
    private let diagnosticsQueue = DispatchQueue(label:"com.neogamelab.neostation.melonx.diagnostics",qos:.utility)
    // Switch discovery fingerprints whole game files (7-16 GB). Hashed here,
    // not on the Dart root isolate (the main thread), and not on libraryQueue,
    // which serializes launches. A launch abandons the hash under way.
    private let fingerprintQueue = DispatchQueue(label:"com.neogamelab.neostation.melonx.fingerprint",qos:.utility)
    private let fingerprintLock = NSLock()
    private var fingerprintGeneration = 0 // fingerprintLock
    private var diagnosticsTimer: DispatchSourceTimer?
    private var nativeSequence: Int64 = 0 // diagnosticsQueue only
    private var performanceSequence: Int64 = 0 // diagnosticsQueue only
    private var diagnosticsChannel: FlutterMethodChannel?
    // Registration may precede attachment of the Flutter view controller.
    // Resolve it from the registrar at launch, never freeze its initial nil value.
    private var registrar: FlutterPluginRegistrar?
    private var runtime: MeloNXRuntimeAPI?
    // libraryQueue only: configuring host logging must not load NativeAOT.
    private var pendingCoreJournalPath: String?
    private var host: MeloNXSessionHost?
    private var sessionView: MeloNXMetalSessionViewController?
    private var starting = false
    private var retiringMemory = false
    private var cancelling = false
    private var libraryMutation = false
    private var libraryRestartRequired = false
    // A run that returned while its host stayed rooted (quarantined until process
    // exit). The game ended; native resources and relaunch refusal remain.
    private var sessionQuarantined = false
    private var contentProgress: (() -> Int32)?
    private var contentCancellation: (() -> Void)?
    private var launchReply: FlutterResult?
    private var frameReady = false
    private var jitReady = false
    private var arenaReady = false
    private var lastFailure = ""
    private var previousAudio: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions, Double, TimeInterval)?
    private var audioObservers: [NSObjectProtocol] = []
    private static let audioOwnership = Notification.Name("RewindBox.MeloNX.AudioOwnership")
    private let tokenLock = NSLock()
    private var launchToken = UUID()

    private func isCurrent(_ token: UUID) -> Bool {
        tokenLock.lock(); defer { tokenLock.unlock() }; return launchToken == token
    }
    private func replaceToken() -> UUID {
        tokenLock.lock(); defer { tokenLock.unlock() }; launchToken = UUID(); return launchToken
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        MeloNXOrientationInstall()
        let instance = MeloNXInternalBridgePlugin()
        instance.registrar = registrar
        instance.installAudioObservers()
        let channel = FlutterMethodChannel(name:"neostation/melonx_internal",binaryMessenger:registrar.messenger())
        instance.diagnosticsChannel = channel
        MeloNXLaunchJournal.sink = { [weak instance] event in instance?.diagnosticsChannel?.invokeMethod("launchDiagnostic",arguments:event) }
        registrar.addMethodCallDelegate(instance,channel:channel)
        MeloNXJitBridgePlugin.register(with:registrar)
    }

    private func startDiagnostics(_ runtime: MeloNXRuntimeAPI) {
        diagnosticsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue:diagnosticsQueue)
        timer.schedule(deadline:.now(),repeating:.milliseconds(300))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.drainDiagnostics(runtime)
        }
        diagnosticsTimer = timer; timer.resume()
    }

    private func drainDiagnostics(_ runtime: MeloNXRuntimeAPI) {
        // The engine builds this report in managed memory, every 300 ms, on this utility queue: in the
        // user-interactive class for the call (MeloNXEngineCallClass).
        let report = MeloNXEngineCallClass.interactive { runtime.diagnostics() }
        for event in report["events"] as? [[String:Any]] ?? [] {
            let sequence = (event["sequence"] as? NSNumber)?.int64Value ?? 0
            guard sequence > nativeSequence else { continue }
            nativeSequence = sequence
            MeloNXLaunchJournal.relayCore(event)
            // The engine's own journal file stays the record; a computer listening gets a copy of each event.
            MeloNXStdioCapture.forwardLive {
                (try? JSONSerialization.data(withJSONObject:event,options:[.sortedKeys])).flatMap { String(data:$0,encoding:.utf8) }.map { "[MeloNX:core] " + $0 }
            }
        }
        // One sample normally, at most preceding+final on stop. Neither is in
        // the Core's 64-event ring. Append exactly once on this utility queue.
        for key in ["precedingPerformance", "performance"] {
            guard var event = report[key] as? [String:Any],
                  let sequence = (event["sequence"] as? NSNumber)?.int64Value,
                  sequence > performanceSequence,
                  let path = MeloNXStdioCapture.journalPath else { continue }
            let generation = (event["generation"] as? NSNumber)?.int64Value ?? -1
            event["context"] = MeloNXStdioCapture.context(generation:generation)
            guard let data = try? JSONSerialization.data(withJSONObject:event,options:[.sortedKeys]),
                  let text = String(data:data,encoding:.utf8) else { continue }
            if MeloNXStdioCapture.appendLine("[MeloNX:core-performance] " + text,to:path,limit:8 * 1024 * 1024) {
                performanceSequence = sequence
            }
        }
    }

    // Accessed only on libraryQueue. Success includes actual dependency loading
    // and native initialization; it never asserts guest execution or JIT.
    private func ensureRuntime() throws -> MeloNXRuntimeAPI {
        if let runtime { return runtime }
        let documents = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        guard !FileManager.default.fileExists(atPath: documents.appendingPathComponent("MeloNX/.rewindbox-transfer.json").path) else { throw MeloNXHostError.load("Library recovery required") }
        guard let frameworks = Bundle.main.privateFrameworksURL else { throw MeloNXHostError.load("Frameworks directory missing") }
        let root = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("MeloNX")
        // The standalone app's MoltenVK unless the player chose RewindBox's,
        // or this build does not carry it.
        var moltenVk = MeloNXMoltenVKChoice.preferred
        if !MeloNXMoltenVKChoice.available(moltenVk,frameworks:frameworks) { moltenVk = 0 }
        // One NativeAOT engine per process. The Switch 2 engine exports rb_s2arm_engine_loaded (same contract as
        // rb_melonx_core_loaded, MeloNXCoreLoaded.h): once it has begun loading, MeloNXCore is not loaded after it.
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern:-2), "rb_s2arm_engine_loaded"),
           unsafeBitCast(symbol, to:(@convention(c) () -> Int32).self)() != 0 {
            throw MeloNXHostError.load("A Switch 2 game already ran in this session of the app: restart RewindBox before starting a Switch game.")
        }
        rb_melonx_core_mark_loading()
        let runtime: MeloNXRuntimeAPI
        do { runtime = try MeloNXRuntimeAPI(library:frameworks.appendingPathComponent("MeloNXCore.framework/MeloNXCore"),frameworks:frameworks,root:root,moltenVk:moltenVk) }
        catch {
            // The switch lives in the game menu: never leave the player stuck
            // on a MoltenVK that does not load. Only a failure to load the
            // private frameworks (configure_native) counts; the next start
            // then uses RewindBox's.
            if moltenVk == 1, case .operation("frameworks", _, _)? = error as? MeloNXHostError {
                MeloNXMoltenVKChoice.preferred = 0
                MeloNXLaunchJournal.record("frameworks","moltenVkPreference",detail:"The private frameworks did not load with the standalone MoltenVK; RewindBox's is used from the next start.")
            }
            throw error
        }
        self.runtime = runtime
        if let path = pendingCoreJournalPath {
            do {
                _ = try runtime.content(path:path,operation:9)
                pendingCoreJournalPath = nil
            } catch {
                MeloNXLaunchJournal.record("journal","deferred",detail:String(describing:error))
            }
        }
        DispatchQueue.main.async { [weak self] in self?.contentProgress = { runtime.contentProgress() }; self?.contentCancellation = { runtime.cancelContent() } }
        return runtime
    }

    /// Whether this build can run a Switch game, answered without opening MeloNXCore and without marking the process
    /// (ensureRuntime alone does both): the engine's framework in the bundle, no library recovery pending, no other
    /// NativeAOT engine in the process (the Switch 2 one), whether MeloNXCore has begun loading (the flag S2Arm reads), and
    /// the memory entitlements (read only; no RAM is committed).
    private func runtimeAvailability() -> [String:Any] {
        let documents = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        let recovery = FileManager.default.fileExists(atPath:documents.appendingPathComponent("MeloNX/.rewindbox-transfer.json").path)
        let framework = Bundle.main.privateFrameworksURL.map {
            FileManager.default.fileExists(atPath:$0.appendingPathComponent("MeloNXCore.framework/MeloNXCore").path)
        } ?? false
        var switch2Engine = false
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern:-2), "rb_s2arm_engine_loaded") {
            switch2Engine = unsafeBitCast(symbol, to:(@convention(c) () -> Int32).self)() != 0
        }
        return ["available":framework && !recovery && !switch2Engine, "framework":framework, "recoveryRequired":recovery,
                "switch2EngineLoaded":switch2Engine, "coreLoaded":rb_melonx_core_loaded() != 0,
                "memoryEntitlements":MeloNXMemoryEntitlements()]
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String:Any] ?? [:]
        switch call.method {
        // The Consoles page asks this on every visit. Through "diagnostics" it loaded MeloNXCore and marked the process,
        // and the Switch 2 engine then refused every launch until RewindBox restarted (IPA 728, 12 Nov). "diagnostics"
        // still loads the engine: the launch path asks it.
        case "availability": result(runtimeAvailability())
        case "memoryEntitlements": result(MeloNXMemoryEntitlements())
        case "storageCapacity":
            do {
                let documents = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                let attributes = try FileManager.default.attributesOfFileSystem(forPath:documents.path)
                result((attributes[.systemFreeSize] as? NSNumber)?.int64Value)
            } catch { result(FlutterError(code:"storageUnavailable",message:"Storage capacity unavailable",details:nil)) }
        case "contentProgress": result(contentProgress?() ?? 0)
        case "cancelContent": contentCancellation?(); result(nil)
        case "fingerprint":
            guard !starting, host?.isSessionActive != true else { result(FlutterError(code:"busy",message:"Close the current game first.",details:nil)); return }
            guard let path = arguments["path"] as? String, path.hasPrefix("/") else {
                result(FlutterError(code:"invalidPath",message:"Invalid game path.",details:nil)); return
            }
            fingerprintLock.lock(); let generation = fingerprintGeneration; fingerprintLock.unlock()
            fingerprintQueue.async { [weak self] in
                let outcome = Self.sha256(path:path) { self?.fingerprintCurrent(generation) == true }
                DispatchQueue.main.async {
                    switch outcome {
                    case .success(let digest): result(digest)
                    case .cancelled: result(FlutterError(code:"cancelled",message:"A game launch took the device.",details:nil))
                    case .failure(let message): result(FlutterError(code:"fingerprintFailed",message:message,details:nil))
                    }
                }
            }
        case "cancelFingerprint": cancelFingerprints(); result(nil)
        case "configureLaunchJournal":
            guard let path = arguments["path"] as? String, path.hasPrefix("/"),
                  URL(fileURLWithPath:path).lastPathComponent == "app.log" else {
                result(FlutterError(code:"invalidJournal",message:"Invalid application journal path.",details:nil)); return
            }
            MeloNXLaunchJournal.configure(path:path)
            MeloNXStdioCapture.configure(path:path)
            libraryQueue.async { [self] in
                do {
                    let documents = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
                    let diagnostics = documents.appendingPathComponent("Diagnostics/Switch",isDirectory:true)
                    try MeloNXLaunchJournal.configureDiagnostics(directory:diagnostics)
                    try MeloNXStdioCapture.configureDiagnostics(directory:diagnostics)
                    let journal = MeloNXStdioCapture.coreJournalPath ?? path
                    pendingCoreJournalPath = journal
                    guard runtime != nil else {
                        DispatchQueue.main.async { result(["success":true,"deferred":true]) }
                        return
                    }
                    // The resident-instance check above prevents a passive load.
                    let response = try ensureRuntime().content(path:journal,operation:9)
                    pendingCoreJournalPath = nil
                    DispatchQueue.main.async { result(response) }
                } catch { DispatchQueue.main.async { result(FlutterError(code:"journalUnavailable",message:String(describing:error),details:nil)) } }
            }
        case "beginLibraryMutation":
            guard !libraryMutation, !starting, !retiringMemory, host?.isSessionActive != true else { result(false); return }
            libraryMutation = true; result(true)
        case "endLibraryMutation": libraryMutation = false; result(nil)
        case "markLibraryRestartRequired": libraryRestartRequired = true; result(nil)
        case "cancelJit":
            guard host?.isSessionActive != true else { result(false); return }
            MeloNXJitAbortTransaction(); result(true)
        // The presented game. A quarantined run has ended and must not keep the
        // frontend's closing route waiting forever; it still blocks relaunch.
        case "isSessionActive": result(starting || retiringMemory || (host?.isSessionActive == true && !sessionQuarantined))
        case "isSessionQuarantined": result(sessionQuarantined)
        // Before any launch, of any engine: a donor the last session could not give back (its allocations were still
        // live when the run returned, or the engine had not reached state 0) is retired again now. The answer is the
        // native proof Dart clears its restriction on: engineQuarantined (a run whose host stayed active: guest
        // resources may still be in use; never cleared before process exit) and donorState after this attempt.
        case "releaseRetainedSession":
            let engineQuarantined = sessionQuarantined || host?.isSessionActive == true
            guard !engineQuarantined, !starting else {
                result(["engineQuarantined":engineQuarantined,"busy":starting,"donorState":MeloNXMemoryLease.shared.snapshot()["donorState"] ?? "off"]); return
            }
            libraryQueue.async { [self] in
                var retired = false
                if let runtime, MeloNXMemoryLease.shared.isRetained {
                    retired = MeloNXMemoryLease.shared.retire(runtime:runtime, reason:"retry before a launch")
                }
                if retired { releaseHostMemoryPressure(reason:"retryBeforeLaunch") }
                let donor = MeloNXMemoryLease.shared.snapshot()
                DispatchQueue.main.async { [self] in
                    let quarantined = sessionQuarantined || host?.isSessionActive == true
                    result(["engineQuarantined":quarantined,"busy":starting,"donorState":donor["donorState"] ?? "off",
                            "donorMappedBytes":donor["donorMappedBytes"] ?? 0])
                }
            }
        case "stop":
            if starting, sessionView == nil {
                if !cancelling {
                    cancelling = true; _ = replaceToken()
                    // Do not detach a debugger under a NativeAOT mapping call.
                    // The serial worker acknowledges cancellation after the
                    // current content/JIT step has returned safely.
                    libraryQueue.async { [self] in DispatchQueue.main.async { [self] in
                        cancelling = false; failLaunch("launchCancelled",stage:"close")
                    } }
                }
            } else { sessionView?.requestClose() }
            result(["success":true,"active":host?.isSessionActive == true])
        case "diagnostics":
            libraryQueue.async { [self] in
                do {
                    _ = try ensureRuntime()
                    DispatchQueue.main.async { [self] in result(["available":true,"initialized":true,"sessionActive":starting || retiringMemory || host?.isSessionActive == true,"jitArenaReady":arenaReady,"gameplayVerified":false,"lastFailure":lastFailure]) }
                } catch {
                    var failure = runtimeAvailability()
                    failure["available"] = false
                    failure["initialized"] = false
                    failure["diagnostic"] = String(describing:error)
                    let report = failure
                    DispatchQueue.main.async { result(report) }
                }
            }
        case "metadata", "installFirmware", "reloadKeys", "firmwareInfo", "inspectUpdate", "inspectDlc", "storageInfo", "saveTarget", "launchPreflight", "inspectUnreal":
            guard !starting, !retiringMemory, host?.isSessionActive != true else { result(FlutterError(code:"busy",message:"Close the current game first.",details:nil)); return }
            let operation: Int32 = ["metadata":0,"installFirmware":1,"reloadKeys":2,"firmwareInfo":3,"inspectUpdate":4,"inspectDlc":5,"storageInfo":6,"saveTarget":7,"launchPreflight":8,"inspectUnreal":10][call.method]!
            var path = arguments["path"] as? String ?? ""
            if operation == 7 {
                guard let data = try? JSONSerialization.data(withJSONObject:arguments),
                      let request = String(data:data,encoding:.utf8) else { result(FlutterError(code:"invalidSave",message:"Invalid save association.",details:nil)); return }
                path = request
            } else if operation == 4 || operation == 5 {
                var addon: [String:Any] = ["path":path]
                if let title = arguments["titleId"] as? String { addon["titleId"] = title }
                if operation == 4, let stage = arguments["expandedPath"] as? String { addon["expandedPath"] = stage }
                guard (operation == 4 || addon["titleId"] != nil),
                      let data = try? JSONSerialization.data(withJSONObject:addon),
                      let request = String(data:data,encoding:.utf8) else { result(FlutterError(code:"invalidTitle",message:"A base-game title is required.",details:nil)); return }
                path = request
            }
            let requestPath = path
            let loadedOnly = arguments["loadedOnly"] as? Bool == true
            libraryQueue.async { [self] in
                // Decide on the runtime's owner queue, not from stale status.
                if loadedOnly && runtime == nil {
                    DispatchQueue.main.async {
                        result(FlutterError(code:"runtimeDeferred",message:"Switch metadata needs an explicit discovery or an already loaded engine.",details:nil))
                    }
                    return
                }
                do { let response = try ensureRuntime().content(path:requestPath,operation:operation); DispatchQueue.main.async { result(response) } }
                catch { DispatchQueue.main.async { result(FlutterError(code:"contentFailed",message:String(describing:error),details:nil)) } }
            }
        // After a profile change made from Dart: an engine already loaded reads the profile file again (operation 12).
        // Never loads the engine; false when none is loaded, a game runs, or the engine has no such operation.
        case "refreshProfiles":
            guard let runtime, !starting, !retiringMemory, host?.isSessionActive != true else { result(false); return }
            libraryQueue.async {
                let refreshed = (try? runtime.content(path:"",operation:12))?["success"] as? Bool == true
                DispatchQueue.main.async { result(refreshed) }
            }
        case "launch": launch(arguments,result:result)
        default: result(FlutterMethodNotImplemented)
        }
    }

    private enum FingerprintOutcome { case success(String), cancelled, failure(String) }

    private func fingerprintCurrent(_ generation: Int) -> Bool {
        fingerprintLock.lock(); defer { fingerprintLock.unlock() }
        return generation == fingerprintGeneration
    }

    private func cancelFingerprints() {
        fingerprintLock.lock(); fingerprintGeneration &+= 1; fingerprintLock.unlock()
    }

    // The lowercase hex SHA-256 of a whole file, as the Dart crypto package
    // writes it, so earlier discovery index entries stay valid. Checked for
    // cancellation between 4 MiB reads; F_NOCACHE keeps gigabytes of reads
    // from evicting other pages.
    private static func sha256(path: String, current: () -> Bool) -> FingerprintOutcome {
        let descriptor = open(path, O_RDONLY)
        guard descriptor >= 0 else { return .failure(String(cString:strerror(errno))) }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_NOCACHE, 1)
        let size = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount:size, alignment:16384)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            guard current() else { return .cancelled }
            let count = read(descriptor, buffer, size)
            if count < 0 {
                if errno == EINTR { continue }
                return .failure(String(cString:strerror(errno)))
            }
            if count == 0 { break }
            hasher.update(bufferPointer:UnsafeRawBufferPointer(start:buffer, count:count))
        }
        return .success(hasher.finalize().map { String(format:"%02x", $0) }.joined())
    }

    private func launch(_ arguments: [String:Any], result: @escaping FlutterResult) {
        let access = MeloNXMemoryEntitlements()
        MeloNXLaunchJournal.record("entitlements", "begin")
        guard access["allowed"] as? Bool == true else { MeloNXLaunchJournal.record("entitlements","failed",detail:"Required entitlements are absent from this signed process."); result(["success":false,"error":"memoryEntitlements","stage":"entitlements","access":access]); return }
        MeloNXLaunchJournal.record("entitlements", "passed")
        guard !libraryRestartRequired else { result(["success":false,"error":"libraryRestartRequired"]); return }
        guard !sessionQuarantined else {
            result(["success":false,"error":"quarantined","errorCode":"quarantined","stage":"close","sessionActive":true,"requiresRestart":true]); return
        }
        guard !libraryMutation, !starting, !retiringMemory, host?.isSessionActive != true else { result(["success":false,"error":"busy"]); return }
        guard let path = arguments["gamePath"] as? String, path.hasPrefix("/"),
              FileManager.default.isReadableFile(atPath:path),
              ["nro","nso","nsp","xci"].contains(URL(fileURLWithPath:path).pathExtension.lowercased()),
              arguments["jitBackend"] as? String == "builtin" else {
            result(["success":false,"error":"invalidLaunch"]); return
        }
        let locale = arguments["locale"] as? String ?? "en"
        let requestedSettings = arguments["graphics"] as? [String:Any] ?? [:]
        let reuseArena = arenaReady
        let token = replaceToken()
        // The integrated helper is the only JIT method. The removed StikDebug
        // fallback took the RX/RW probe below on iOS 26, which kills the process.
        let universal = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
        starting = true; cancelling = false; launchReply = result; frameReady = false; jitReady = reuseArena
        cancelFingerprints()
        MeloNXStrings.locale = locale
        libraryQueue.async { [self] in
            var stage = "frameworks"
            do {
                guard isCurrent(token) else { return }
                let runtime = try ensureRuntime()
                DispatchQueue.main.async { [weak self] in self?.startDiagnostics(runtime) }
                stage = "contentPreflight"
                let preflight = try runtime.content(path:path,operation:8)
                guard preflight["success"] as? Bool == true else {
                    DispatchQueue.main.async { [self] in
                        guard isCurrent(token) else { return }
                        failLaunch(preflight["errorCode"] as? String ?? "invalidContent",
                            diagnostic:preflight["diagnostic"] as? String ?? "Native content preflight rejected the game.",
                            stage:preflight["stage"] as? String ?? "contentPreflight", nativeStatus:(preflight["nativeStatus"] as? NSNumber)?.int64Value ?? 1)
                    }
                    return
                }
                let titleID = preflight["titleId"] as? String
                guard isCurrent(token) else { return }
                let settings = MeloNXHogwartsGraphics.resolve(requestedSettings,title:titleID)
                try runtime.prepareGraphics(settings,universalJit:universal)
                MeloNXLaunchJournal.record("configuration","hogwartsPolicy",detail:MeloNXHogwartsGraphics.diagnostic(settings,title:titleID))
                var identity: [String:Any] = [:]
                if let identityURL = Bundle.main.url(forResource:"MeloNX-native-identity",withExtension:"json"),
                   let data = try? Data(contentsOf:identityURL),
                   let parsed = try? JSONSerialization.jsonObject(with:data) as? [String:Any] {
                    identity = parsed
                }
                MeloNXLaunchJournal.record("provenance","packaged",detail:MeloNXHogwartsGraphics.provenance(info:Bundle.main.infoDictionary ?? [:],identity:identity))
                MeloNXStdioCapture.prepareSession(titleID:titleID,info:Bundle.main.infoDictionary ?? [:],identity:identity)
                stage = "jit"
                MeloNXLaunchJournal.record("jit", "begin")
                if !reuseArena {
                    MeloNXLaunchJournal.record("jitProbe", "begin", detail:universal ? "Checking the selected helper's core-mapping handshake." : "Checking executable RX/RW aliases for the RewindBox PID.")
                    let authorized = universal
                        ? (MeloNXJitHasActiveCoreHandshake() && MeloNXJitConfirmCoreLoadHandoff())
                        : ((MeloNXJitExecutableMappingProbe()["success"] as? Bool) == true)
                    guard authorized else { throw MeloNXHostError.prepare(-1,"The selected method did not authorize executable mappings for the RewindBox PID.") }
                    MeloNXLaunchJournal.record("jitProbe", "passed")
                }
                // Prepare both the shared cache and native signal mapping before
                // creating guest threads. This is the standalone MeloNX order.
                try runtime.prepareJit()
                if !reuseArena {
                    var message: NSString?
                    guard MeloNXJitWaitForDetach(120,&message) else {
                        throw MeloNXHostError.prepare(-1,message as String? ?? "The JIT helper did not confirm detach.")
                    }
                }
                MeloNXLaunchJournal.record("jit", "passed", detail:"Actual engine mapping verified; selected helper transaction completed.")
                // Cache actual one-time JIT success even if donor setup or UIKit fails.
                DispatchQueue.main.async { [self] in arenaReady = true }
                self.releaseHostMemoryPressure(reason:"preLaunch")
                stage = "memory"
                try MeloNXMemoryLease.shared.prepare(runtime:runtime,enabled:settings["donateMemory"] as? Bool ?? true,
                    isCurrent:{ [weak self] in self?.isCurrent(token) == true })
                guard isCurrent(token) else {
                    _ = MeloNXMemoryLease.shared.retire(runtime:runtime, reason:"cancelled after memory prepare")
                    return
                }
                DispatchQueue.main.async { [self] in
                    // The arena and helper detach have succeeded independently
                    // of UIKit. A presentation failure must not reattach a helper
                    // waiting for the already-completed one-time arena handshake.
                    arenaReady = true
                    guard isCurrent(token) else { return }
                    jitReady = true
                    MeloNXLaunchJournal.record("presentation", "begin")
                    MeloNXPresentation.whenReady(
                        preferred: { [weak self] in self?.registrar?.viewController },
                        isCurrent: { [weak self] in self?.isCurrent(token) == true }
                    ) { [self] presenter in
                        guard isCurrent(token) else { return }
                        guard let presenter else {
                            failLaunch("presentationUnavailable", diagnostic:"No attached foreground application controller became available.", stage:"presentation")
                            return
                        }
                        do { try acquireAudio() }
                        catch { failLaunch("audioUnavailable",diagnostic:String(describing:error)); return }
                        let host = MeloNXSessionHost(api:runtime.session); self.host = host
                        let view = MeloNXMetalSessionViewController(host:host,game:URL(fileURLWithPath:path),locale:locale,runtime:runtime,titleID:titleID,settings:settings,
                            saveSettings:{ [weak self] updated, completion in
                                guard let self, self.isCurrent(token), let channel = self.diagnosticsChannel else { completion(false); return }
                                channel.invokeMethod("saveGameGraphics",arguments:["gamePath":path,"settings":updated]) { reply in
                                    completion((reply as? Bool) == true)
                                }
                            },
                            bridgeInvoke:{ [weak self] method, arguments, completion in
                                DispatchQueue.main.async {
                                    guard let self, self.isCurrent(token), let channel = self.diagnosticsChannel else { completion(nil); return }
                                    channel.invokeMethod(method, arguments: arguments) { reply in
                                        completion(reply)
                                    }
                                }
                            },
                            beforeRun:{ [weak self] in
                                guard let self else { return false }
                                // The frontend audio device may close during UIKit
                                // presentation. Reassert ownership after that handoff,
                                // immediately before the Apple backend is created.
                                let authorize = { () -> Bool in
                                    guard self.isCurrent(token), self.jitReady else { return false }
                                    do { try self.activateAudio(reason:"beforeRun"); return true }
                                    catch { MeloNXLaunchJournal.record("audio","failed",detail:String(describing:error)); return false }
                                }
                                let authorized = Thread.isMainThread ? authorize() : DispatchQueue.main.sync(execute:authorize)
                                // Still on the thread that runs the engine, right before it
                                // starts (the session queue; never UIKit's main thread).
                                if authorized && !Thread.isMainThread {
                                    let priority = MeloNXEmulationPriority.applyToCurrentThread()
                                    MeloNXLaunchJournal.record("session","emulationPriority",code:Int64(priority.status),detail:"Choice \(MeloNXEmulationPriority.preferred); engine thread QoS " + MeloNXEmulationPriority.name(priority.qos))
                                }
                                return authorized
                            },firstFrame:{ [weak self] in guard let self, self.isCurrent(token) else { return }; MeloNXLaunchJournal.record("firstFrame","passed",detail:"CAMetalDrawable presentedTime confirmed."); self.frameReady = true; self.completeLaunchIfReady() }) { [weak self] outcome in
                                guard let self else { return }
                                let stillActive = self.host?.isSessionActive == true
                                let beforeCloseSummary = self.captureHostMemorySummary(runtime:runtime, quarantined: stillActive)
                                guard self.isCurrent(token) else {
                                    MeloNXLaunchJournal.record("memory","beforeClosePurge",detail:"Host memory before stale close purge: " + beforeCloseSummary)
                                    self.libraryQueue.async {
                                        _ = MeloNXMemoryLease.shared.retire(runtime:runtime)
                                        self.releaseHostMemoryPressure(reason:"staleClose", runtime:runtime)
                                    }
                                    return
                                }
                                if self.launchReply != nil {
                                    let detail: String
                                    switch outcome { case .success: detail = "The game closed before launch authorization completed."; case .failure(let error): detail = error.description }
                                    var status: Int64 = 0
                                    if case .failure(let error) = outcome {
                                        switch error { case .prepare(let code,_): status = code; case .run(let code,_): status = Int64(code); default: break }
                                    }
                                    let native = runtime.diagnostics()
                                    self.failLaunch(native["errorCode"] as? String ?? "launchFailed",diagnostic:detail,
                                        stage:native["stage"] as? String ?? "session",nativeStatus:status)
                                }
                                self.starting = false; self.sessionView = nil
                                if case .failure(let error) = outcome { self.lastFailure = error.description }
                                self.diagnosticsQueue.async { [self] in
                                    drainDiagnostics(runtime)
                                    runtime.resetDiagnosticsCache()
                                }
                                self.diagnosticsTimer?.cancel(); self.diagnosticsTimer = nil
                                // The completion runs after the native run returned. A host still
                                // active now is retained, not presented: end the frontend route.
                                if stillActive {
                                    self.sessionQuarantined = true
                                    MeloNXLaunchJournal.record("memory","beforeClosePurge",detail:"Host memory before quarantined close purge: " + beforeCloseSummary)
                                    self.libraryQueue.async { [self] in
                                        let retired = MeloNXMemoryLease.shared.retire(runtime:runtime)
                                        let afterSummary = self.releaseHostMemoryPressure(reason:"quarantinedClose", quarantined:true, runtime:runtime, includeBreakdown:true)
                                        MeloNXLaunchJournal.record("close","quarantined",detail:"Session close quarantined (donorRetired=\(retired)): " + afterSummary)
                                    }
                                    _ = self.replaceToken()
                                    self.diagnosticsChannel?.invokeMethod("sessionEnded",arguments:["reason":"quarantined","quarantined":true])
                                    return
                                }
                                // Retire donated guest memory and return freed malloc pages to iOS
                                // before signaling session end, so switching immediately to 3DS or
                                // another console never overlaps donor teardown.
                                if self.host?.isSessionActive != true { self.restoreAudio() }
                                MeloNXLaunchJournal.record("memory","beforeClosePurge",detail:"Host memory before close purge: " + beforeCloseSummary)
                                self.retiringMemory = true
                                self.libraryQueue.async { [self] in
                                    let retryDelays: [TimeInterval] = [0.05, 0.1, 0.15, 0.2, 0.25, 0.25]
                                    var retired = MeloNXMemoryLease.shared.retire(runtime:runtime)
                                    var attempt = 0
                                    while !retired && MeloNXMemoryLease.shared.isRetained && attempt < retryDelays.count {
                                        Thread.sleep(forTimeInterval:retryDelays[attempt])
                                        attempt += 1
                                        retired = MeloNXMemoryLease.shared.retire(runtime:runtime,reason:"post-close retry \(attempt)")
                                    }
                                    let afterSummary = self.releaseHostMemoryPressure(reason:"close", quarantined:false, runtime:runtime, includeBreakdown:true)
                                    DispatchQueue.main.async { [self] in
                                        self.retiringMemory = false
                                        if self.host?.isSessionActive != true { self.host = nil; self.restoreAudio() }
                                        let quarantined = self.host?.isSessionActive == true
                                        if quarantined { self.sessionQuarantined = true }
                                        MeloNXLaunchJournal.record("close",quarantined ? "quarantined" : "passed",detail:"Session close \(quarantined ? "quarantined" : "passed") (donorRetired=\(retired)): " + afterSummary)
                                        _ = self.replaceToken()
                                        self.diagnosticsChannel?.invokeMethod("sessionEnded",arguments:["reason":quarantined ? "quarantined" : "closed","quarantined":quarantined,"donorRetired":retired])
                                    }
                                }
                            }
                        sessionView = view
                        if view.hasSkin {
                            MeloNXOrientationSetGameMask(view.skinOrientationMask)
                        }
                        // The engine starts in viewDidAppear, after its Metal view is attached.
                        // Avoid putting the modal animation on every game's launch path.
                        presenter.present(view,animated:false) {
                            guard self.isCurrent(token) else { return }
                            guard view.viewIfLoaded?.window != nil || view.presentingViewController != nil else {
                                MeloNXOrientationSetGameMask(UIInterfaceOrientationMask(rawValue: 0))
                                if self.sessionView === view { self.sessionView = nil }
                                if self.host?.isSessionActive != true { self.host = nil }
                                self.failLaunch("presentationUnavailable", diagnostic:"UIKit did not attach the embedded MeloNX view to a live foreground window.", stage:"presentation")
                                return
                            }
                            MeloNXLaunchJournal.record("presentation", "passed", detail:"Embedded MeloNX view attached to the foreground application window.")
                        }
                    }
                }
            } catch {
                let native = self.runtime?.diagnostics() ?? [:]
                let nativeCode = native["errorCode"] as? String ?? ""
                var status: Int64 = 1
                if let failure = error as? MeloNXHostError {
                    switch failure {
                    case .prepare(let code,_): status = code
                    case .operation(let failedStage,let code,_): stage = failedStage; status = code
                    default: break
                    }
                }
                DispatchQueue.main.async { [self] in
                    guard isCurrent(token) else { return }
                    failLaunch(nativeCode.isEmpty ? (stage.hasPrefix("jit") ? "jitUnavailable" : "runtimeUnavailable") : nativeCode,diagnostic:String(describing:error),
                        stage:nativeCode.isEmpty ? stage : (native["stage"] as? String ?? stage),nativeStatus:status)
                }
            }
        }
    }

    private func completeLaunchIfReady() {
        guard frameReady, jitReady, let reply = launchReply else { return }
        // Launch success still requires a real frame, separately from the
        // process-local arena/detach proof cached before presentation.
        starting = false; launchReply = nil
        MeloNXLaunchJournal.record("launchResult", "passed", detail:"First Metal presentation and actual engine JIT authorization confirmed.")
        reply(["success":true,"firstMetalFramePresented":true,"jitMappingConfirmed":true,"pid":ProcessInfo.processInfo.processIdentifier])
    }
    private func failLaunch(_ code: String, diagnostic: String = "", stage: String = "launch", nativeStatus: Int64 = 1) {
        lastFailure = diagnostic
        if let runtime {
            libraryQueue.async { [self] in
                _ = MeloNXMemoryLease.shared.retire(runtime:runtime)
                releaseHostMemoryPressure(reason:"failLaunch")
            }
        }
        if let runtime { diagnosticsQueue.sync { drainDiagnostics(runtime) } }
        let errorCode = code.isEmpty ? "launchFailed" : code
        MeloNXLaunchJournal.record(stage,"failed",code:nativeStatus,detail:errorCode + ": " + diagnostic)
        let reply = launchReply; launchReply = nil; starting = false
        if host?.isSessionActive != true { restoreAudio(); MeloNXJitAbortTransaction() }
        if host?.isSessionActive != true { diagnosticsTimer?.cancel(); diagnosticsTimer = nil }
        reply?(["success":false,"error":errorCode,"errorCode":errorCode,"stage":stage,"nativeStatus":nativeStatus,
            "diagnostic":diagnostic,"sessionActive":host?.isSessionActive == true,"requiresRestart":host?.isSessionActive == true || errorCode == "jitRestartRequired" || (MeloNXMemoryLease.shared.snapshot()["donorState"] as? String) == "retained"])
    }
    private func captureHostMemorySummary(runtime: MeloNXRuntimeAPI? = nil, quarantined: Bool? = nil) -> String {
        func mib(_ raw: Any?) -> String {
            guard let bytes = (raw as? NSNumber)?.uint64Value else { return "-" }
            return String(format: "%.1f", Double(bytes) / 1048576.0)
        }
        let snap = MeloNXMemorySnapshot() as? [String: Any] ?? [:]
        let lease = MeloNXMemoryLease.shared.snapshot()
        let donorState = lease["donorState"] as? String ?? "unknown"
        let donorMiB = mib(lease["donorMappedBytes"])
        let donorOutstanding = (lease["donorOutstandingRegions"] as? Bool ?? false) ? 1 : 0
        let isQuarantined = quarantined ?? (sessionQuarantined || host?.isSessionActive == true)
        var mtlMiB = "-"
        #if canImport(Metal)
        if let dev = MTLCreateSystemDefaultDevice() {
            mtlMiB = String(format: "%.1f", Double(dev.currentAllocatedSize) / 1048576.0)
        }
        #endif
        var donorEnginePart = ""
        if let engine = (runtime ?? self.runtime)?.memorySnapshot(), !engine.isEmpty {
            let allocs = engine["donorAllocations"] ?? "-"
            donorEnginePart = ", donorUsed=\(mib(engine["donorUsedBytes"]))MiB/allocs=\(allocs)"
        }
        let zoneSummary = MeloNXMemoryBreakdown.zones()
        return "fp=\(mib(snap["footprintBytes"])) MiB, res=\(mib(snap["residentBytes"])) MiB, comp=\(mib(snap["compressedBytes"])) MiB, internal=\(mib(snap["internalBytes"])) MiB, gfx=\(mib(snap["graphicsBytes"]))+\(mib(snap["graphicsCompressedBytes"])) MiB, reusable=\(mib(snap["reusableBytes"])) MiB, avail=\(mib(snap["availableBytes"])) MiB, mtlDev=\(mtlMiB) MiB, donor=\(donorState)/\(donorMiB)MiB/outstanding=\(donorOutstanding)\(donorEnginePart), zones=\(zoneSummary), quarantined=\(isQuarantined ? 1 : 0)"
    }
    @discardableResult
    private func releaseHostMemoryPressure(reason: String, quarantined: Bool? = nil, runtime: MeloNXRuntimeAPI? = nil, includeBreakdown: Bool = false) -> String {
        MeloNXSkinOverlay.clearImageCache()
        URLCache.shared.removeAllCachedResponses()
        let relieved = malloc_zone_pressure_relief(nil, 0)
        let summary = captureHostMemorySummary(runtime: runtime, quarantined: quarantined)
        // Prefix prose so MeloNXLaunchJournal's leading key=value scrubber never redacts this line.
        MeloNXLaunchJournal.record("memory","pressureRelief",detail:"Host memory pressure relief (\(reason)): malloc_relief=\(relieved); " + summary)
        if includeBreakdown {
            let breakdown = MeloNXMemoryBreakdown.describe(seconds: 0, mayWalk: { true })
            MeloNXLaunchJournal.record("memory","afterCloseBreakdown",detail:"Host VM breakdown after \(reason): " + breakdown)
        }
        return summary
    }
    private func acquireAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        if previousAudio == nil {
            previousAudio = (audio.category,audio.mode,audio.categoryOptions,
                             audio.preferredSampleRate,audio.preferredIOBufferDuration)
            NotificationCenter.default.post(name:Self.audioOwnership,object:nil,userInfo:["active":true])
        }
        try audio.setCategory(.playback,mode:.default,options:[])
        // Preferences are requests, not assumed hardware formats. Log the
        // actual route/rate/quantum after activation for internal diagnostics.
        do { try audio.setPreferredSampleRate(48000); try audio.setPreferredIOBufferDuration(256.0 / 48000.0) }
        catch { MeloNXLaunchJournal.record("audio","preferenceUnavailable",detail:String(describing:error)) }
        try activateAudio(reason:"acquired")
    }

    private func activateAudio(reason: String) throws {
        guard previousAudio != nil else { return }
        let audio = AVAudioSession.sharedInstance()
        if audio.category != .playback || audio.mode != .default || !audio.categoryOptions.isEmpty {
            try audio.setCategory(.playback,mode:.default,options:[])
        }
        try audio.setActive(true)
        let routes = audio.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator:",")
        MeloNXLaunchJournal.record("audio",reason,detail:"Apple backend; rate: \(audio.sampleRate); I/O ms: \(audio.ioBufferDuration * 1000); category: \(audio.category.rawValue); route: \(routes)")
    }

    private func installAudioObservers() {
        let center = NotificationCenter.default
        audioObservers.append(center.addObserver(forName:UIApplication.didBecomeActiveNotification,object:nil,queue:.main) { [weak self] _ in
            guard let self, self.previousAudio != nil else { return }
            do { try self.activateAudio(reason:"foreground") }
            catch { MeloNXLaunchJournal.record("audio","failed",detail:String(describing:error)) }
        })
        audioObservers.append(center.addObserver(forName:AVAudioSession.routeChangeNotification,object:AVAudioSession.sharedInstance(),queue:.main) { [weak self] _ in
            guard let self, self.previousAudio != nil else { return }
            let audio = AVAudioSession.sharedInstance()
            guard audio.category != .playback || audio.mode != .default || !audio.categoryOptions.isEmpty else { return }
            do { try self.activateAudio(reason:"ownershipRestored") }
            catch { MeloNXLaunchJournal.record("audio","failed",detail:String(describing:error)) }
        })
        // Every interruption of the game's audio session is journaled (a call,
        // Siri, a recording's microphone, another app); only an end that
        // allows resuming reactivates it, as before.
        audioObservers.append(center.addObserver(forName:AVAudioSession.interruptionNotification,object:AVAudioSession.sharedInstance(),queue:.main) { [weak self] event in
            guard let self, self.previousAudio != nil else { return }
            let type = (event.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue
            let raw = (event.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue
            let ended = type == AVAudioSession.InterruptionType.ended.rawValue
            let resume = raw.map { AVAudioSession.InterruptionOptions(rawValue:$0).contains(.shouldResume) } ?? false
            if type == AVAudioSession.InterruptionType.began.rawValue { MeloNXLaunchJournal.record("audio","interruptionBegan") }
            else if ended { MeloNXLaunchJournal.record("audio","interruptionEndReceived",detail:resume ? "shouldResume: yes" : "shouldResume: no") }
            guard ended, resume else { return }
            do { try self.activateAudio(reason:"interruptionEnded") }
            catch { MeloNXLaunchJournal.record("audio","failed",detail:String(describing:error)) }
        })
    }

    deinit {
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private func restoreAudio() {
        guard let previousAudio else { return }; self.previousAudio = nil
        let audio = AVAudioSession.sharedInstance()
        defer { NotificationCenter.default.post(name:Self.audioOwnership,object:nil,userInfo:["active":false]) }
        do {
            try audio.setCategory(previousAudio.0,mode:previousAudio.1,options:previousAudio.2)
            try audio.setPreferredSampleRate(previousAudio.3)
            try audio.setPreferredIOBufferDuration(previousAudio.4)
        }
        catch { NSLog("[MeloNX] Audio restoration failed: %@",String(describing:error)) }
    }
}
