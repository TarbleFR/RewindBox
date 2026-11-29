import Flutter
import UIKit

@main final class ProbeApp:UIResponder,UIApplicationDelegate {
    func application(_ app:UIApplication,configurationForConnecting session:UISceneSession,
                     options:UIScene.ConnectionOptions)->UISceneConfiguration {
        let configuration=UISceneConfiguration(name:"Probe",sessionRole:session.role)
        configuration.delegateClass=ProbeScene.self;return configuration
    }
}
final class ProbeScene:UIResponder,UIWindowSceneDelegate {
    var window:UIWindow?
    let registrar=PresentationRegistrar()
    var plugin:MeloNXInternalBridgePlugin!
    var checks=0
    var started=false
    let old=Bundle.main.object(forInfoDictionaryKey:"OldControl") as? Bool == true
    var game=""
    var legacy:URL!
    var diagnostics:URL!
    func performanceText()->String {
        guard let diagnostics else {return ""}
        return (try? String(contentsOf:diagnostics.appendingPathComponent("MeloNX-performance.log"),encoding:.utf8)) ?? ""
    }
    func performanceRows()->[[String:Any]] {
        performanceText().split(separator:"\n").compactMap { line -> [String:Any]? in
            let prefix="[MeloNX:core-performance] "
            guard line.hasPrefix(prefix) else {return nil}
            return try? JSONSerialization.jsonObject(with:Data(line.dropFirst(prefix.count).utf8)) as? [String:Any]
        }
    }
    func awaitDiagnostic(_ label:String,until deadline:Date = Date().addingTimeInterval(5),
                         condition:@escaping()->Bool,then:@escaping()->Void) {
        if condition() {checks += 1;then();return}
        guard Date() < deadline else {finish(false,label);return}
        DispatchQueue.main.asyncAfter(deadline:.now()+0.05) {
            self.awaitDiagnostic(label,until:deadline,condition:condition,then:then)
        }
    }
    func scene(_ scene:UIScene,willConnectTo session:UISceneSession,options:UIScene.ConnectionOptions) {
        guard let scene=scene as? UIWindowScene else { return }
        // The exact registration ordering that the previous code mishandled.
        assert(registrar.viewController == nil)
        MeloNXInternalBridgePlugin.register(with:registrar)
        plugin=registrar.plugin as? MeloNXInternalBridgePlugin
        window=UIWindow(windowScene:scene);window?.rootViewController=UIViewController()
        let docs=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        legacy=docs.appendingPathComponent("app.log")
        diagnostics=docs.appendingPathComponent("Diagnostics/Switch",isDirectory:true)
        try! Data("legacy fixture\n".utf8).write(to:legacy)
        game=docs.appendingPathComponent("original-probe.nro").path
        try! Data([1,2,3,4]).write(to:URL(fileURLWithPath:game))
    }
    func sceneDidBecomeActive(_ scene:UIScene) {
        guard !started else { return };started=true
        if old {
            window?.makeKeyAndVisible()
            registrar.viewController=window?.rootViewController
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.1) {
            if self.old { self.noWindow();return }
            // The Consoles page's probe (IPA 728): it answers without loading MeloNXCore or marking the process.
            self.call("availability") { availability in
                self.check(availability["coreLoaded"] as? Bool == false && availability["available"] is Bool &&
                           availability["framework"] is Bool && availability["recoveryRequired"] as? Bool == false &&
                           availability["switch2EngineLoaded"] as? Bool == false && availability["memoryEntitlements"] is [String:Any],
                           "availability answers before any load")
                self.check(MeloNXRuntimeAPI.constructed == 0 && coreMarkedLoading == 0,
                           "availability never constructs the runtime nor marks the process")
                self.call("configureLaunchJournal",["path":self.legacy.path]) { result in
                    self.check(result["success"] as? Bool == true,"journal configuration through actual plugin")
                    self.check(result["deferred"] as? Bool == true &&
                               MeloNXRuntimeAPI.constructed == 0 && coreMarkedLoading == 0 &&
                               Probe.journalPath.isEmpty,"journal setup leaves runtime unloaded")
                    self.noWindow()
                }
            }
        }
    }
    func check(_ value:Bool,_ message:String) {
        guard value else { finish(false,message);return };checks += 1
    }
    func call(_ method:String,_ arguments:[String:Any]=[:],_ completion:@escaping([String:Any])->Void) {
        plugin.handle(FlutterMethodCall(methodName:method,arguments:arguments)) { value in
            completion(value as? [String:Any] ?? [:])
        }
    }
    func launch(_ completion:@escaping([String:Any])->Void) {
        call("launch",["gamePath":game,"jitBackend":"builtin","locale":"fr"],completion)
    }
    func noWindow() {
        launch { result in
            self.check(result["error"] as? String == "presentationUnavailable","no-window refusal")
            self.check(Probe.detachCalls == 1 && Probe.starts == 0,"prepared without guest")
            self.call("diagnostics") { status in
                self.check(status["jitArenaReady"] as? Bool == !self.old,"arena retained independently of presentation")
                if !self.old {
                    // "diagnostics" and the launch keep loading the engine they use, once; the probe then reports it.
                    self.check(MeloNXRuntimeAPI.constructed == 1 && coreMarkedLoading == 1,"the launch path loads the runtime once")
                    self.check(Probe.journalPath == self.diagnostics.appendingPathComponent("MeloNX-core.log").path,"deferred journal applied on first actual load")
                    self.call("availability") { availability in
                        self.check(availability["coreLoaded"] as? Bool == true && MeloNXRuntimeAPI.constructed == 1,
                                   "availability reports the loaded engine without a second load")
                    }
                }
                self.window?.makeKeyAndVisible()
                self.registrar.viewController=self.window?.rootViewController
                DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { self.attachedAfterRegistration() }
            }
        }
    }
    func attachedAfterRegistration() {
        launch { result in
            if self.old {
                self.check(result["success"] as? Bool == false && Probe.detachCalls == 2,"old retry repeats completed handshake")
                self.finish(true,"old registration/retry failure reproduced");return
            }
            self.check(result["success"] as? Bool == true,"late registrar attachment launches")
            self.check(Probe.detachCalls == 1 && Probe.handshakes == 1,"no second one-time handshake")
            self.check(self.window?.rootViewController?.presentedViewController?.viewIfLoaded?.window === self.window,"actual UIKit presentation")
            self.performanceRouting()
        }
    }
    func performanceRouting() {
        // The engine snapshot is an explicit boundary double. The actual Swift
        // plugin polls, orders, deduplicates, enriches and writes these events.
        let initialPolls=Probe.pollCount
        Probe.setReport(["events":[],"performance":["sequence":101,"stage":"performance","status":"sample",
            "generation":1,"nativeStatus":0,"diagnostic":"{\"schema\":1}",
            "timestampUTC":"2026-10-31T00:00:00Z","pid":ProcessInfo.processInfo.processIdentifier]])
        // Utility queues need not run before a fixed wall-clock delay on a
        // freshly booted simulator. Observe the actual persisted sample and
        // multiple subsequent snapshots before asking the session to finish.
        awaitDiagnostic("sample persisted while repeated snapshots remain deduplicated",condition:{
            Probe.pollCount >= initialPolls + 3 &&
                self.performanceRows().contains { ($0["sequence"] as? Int) == 101 }
        }) {
            self.check(self.performanceRows().count == 1,"repeated sample polls persist one row")
            self.close {
              self.awaitDiagnostic("final performance persisted after native run",condition:{
                self.performanceRows().contains { ($0["sequence"] as? Int) == 102 }
              }) {
                let rows=self.performanceRows()
                self.check(rows.count == 2,"native performance sample/final persisted exactly once")
                self.check(rows.compactMap {$0["sequence"] as? Int} == [101,102],"preceding/current sequence order")
                self.check(rows.compactMap {$0["status"] as? String} == ["sample","final"],"post-run final drain")
                self.check(rows.allSatisfy { row in
                    let context=row["context"] as? [String:String] ?? [:]
                    return context["generation"] == "1" && context["titleId"] == "0100AAAA00000000" &&
                        context["build"] == "1" && context["pid"] == String(ProcessInfo.processInfo.processIdentifier) &&
                        context["coreSource"] != nil && context["session"] != nil
                },"immutable native performance context")
                self.check((try? String(contentsOf:self.legacy,encoding:.utf8)) == "legacy fixture\n","legacy journal retained")
                self.fallback()
              }
            }
        }
    }
    func close(_ next:@escaping()->Void) {
        call("stop") { _ in
            DispatchQueue.main.asyncAfter(deadline:.now()+0.2,execute:next)
        }
    }
    func fallback() {
        registrar.viewController=nil
        window?.rootViewController=UINavigationController(rootViewController:UIViewController())
        DispatchQueue.main.asyncAfter(deadline:.now()+0.2) {
            self.launch { result in
                self.check(result["success"] as? Bool == true,"nil registrar uses live application window")
                self.check(Probe.detachCalls == 1 && Probe.starts == 2,"relaunch preserves arena")
                self.close { self.modal() }
            }
        }
    }
    func modal() {
        let sheet=UIViewController();sheet.modalPresentationStyle = .overFullScreen
        window?.rootViewController?.present(sheet,animated:false) {
            self.launch { result in
                self.check(result["success"] as? Bool == true,"existing UIKit modal traversed")
                self.check(sheet.presentedViewController is MeloNXMetalSessionViewController,"presented above current modal")
                self.close { sheet.dismiss(animated:false) { self.cancelWhileWaiting() } }
            }
        }
    }
    func cancelWhileWaiting() {
        window?.isHidden=true
        let starts=Probe.starts
        launch { result in
            self.check(result["error"] as? String == "launchCancelled","pending presentation cancellation")
            self.window?.makeKeyAndVisible()
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) {
                self.check(Probe.starts == starts,"cancelled launch cannot present later")
                MeloNXMemoryLease.shared.retained = true
                self.launch { failed in
                    self.check(failed["requiresRestart"] as? Bool == true,"retained donor blocks restart")
                    self.check(Probe.detachCalls == 1 && Probe.starts == starts,"memory refusal preserves prepared JIT and starts no guest")
                    self.finish(true,"presentation, retry and donor quarantine passed")
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+0.15) { self.call("stop") { _ in } }
    }
    func finish(_ success:Bool,_ detail:String) {
        let result:[String:Any]=["result":success ? "passed":"failed","oldControl":old,
            "checks":checks,"detail":detail,"actualUIKit":true,"actualFlutterFramework":true,
            "registrarBoundaryDouble":true,"engineAndJitDouble":true,"guestFrameDouble":true,
            "nativeDiagnosticsBoundaryDouble":true,"actualPluginDiagnosticsRouting":!old,
            "diagnosticPollCount":Probe.pollCount,"performanceJournal":performanceText(),
            "physicalDeviceTested":false,"gameplayTested":false,"detachCalls":Probe.detachCalls,"presentedSessions":Probe.starts]
        let docs=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0]
        try! JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys]).write(to:docs.appendingPathComponent("presentation.json"),options:.atomic)
        if !success { fatalError(detail) }
    }
}
