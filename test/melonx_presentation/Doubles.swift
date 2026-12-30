// Only engine/JIT/guest boundaries are doubled. UIKit and Flutter's Objective-C
// framework, the production registrar code and presentation resolver are real.
import Flutter
import UIKit

enum Probe {
    static var detachCalls=0; static var handshakes=0; static var starts=0
    private static let lock=NSLock()
    private static var report:[String:Any] = ["events":[]]
    private static var polls=0
    private static var journal=""
    static func setReport(_ value:[String:Any]) { lock.lock(); report=value; lock.unlock() }
    static func snapshot()->[String:Any] { lock.lock(); defer {lock.unlock()}; polls += 1; return report }
    static var pollCount:Int { lock.lock(); defer {lock.unlock()}; return polls }
    static func setJournal(_ path:String) { lock.lock(); journal=path; lock.unlock() }
    static var journalPath:String { lock.lock(); defer {lock.unlock()}; return journal }
    static func finalPerformance() {
        lock.lock(); defer {lock.unlock()}
        guard let previous=report["performance"] as? [String:Any],previous["status"] as? String == "sample" else {return}
        var final=previous;final["sequence"]=102;final["status"]="final"
        report["precedingPerformance"]=previous;report["performance"]=final
    }
}
func MeloNXMemoryEntitlements() -> [String:Any] { ["allowed":true] }
func MeloNXJitHasActiveCoreHandshake() -> Bool { true }
func MeloNXJitConfirmCoreLoadHandoff() -> Bool { Probe.handshakes += 1; return true }
func MeloNXJitExecutableMappingProbe() -> [String:Any] { ["success":true] }
func MeloNXJitWaitForDetach(_ timeout: Double, _ message: inout NSString?) -> Bool {
    Probe.detachCalls += 1
    // A second helper cannot observe a one-time arena initialization again.
    return Probe.detachCalls == 1
}
func MeloNXJitAbortTransaction() {}
enum MeloNXJitBridgePlugin { static func register(with registrar: FlutterPluginRegistrar) {} }
enum MeloNXStrings { static var locale="en" }
// MeloNXCoreLoaded.h: the plugin marks the process before it loads MeloNXCore. Declared here as the bridging header of
// this test is the registrar's.
var coreMarkedLoading = 0
func rb_melonx_core_mark_loading() { coreMarkedLoading += 1 }
// The exported flag S2Arm reads: set once the process has begun loading MeloNXCore.
func rb_melonx_core_loaded() -> Int32 { coreMarkedLoading > 0 ? 1 : 0 }
// MeloNXOrientation.h: per-session orientation mask for portrait/dual Switch skins.
func MeloNXOrientationInstall() {}
func MeloNXOrientationSetGameMask(_ mask: UIInterfaceOrientationMask) {}
enum MeloNXLaunchJournal {
    static var sink: (([String:Any])->Void)?
    static var path: String? { nil }
    static func configure(path:String) {}
    static func configureDiagnostics(directory:URL) throws {}
    static func relayCore(_ event:[String:Any]) {}
    static func record(_ stage:String,_ status:String,code:Int64=0,detail:String="") {}
}
enum MeloNXHostError: Error {
    case load(String), prepare(Int64,String), run(Int32,String), operation(String,Int64,String)
    var description:String { String(describing:self) }
}
final class SessionAPI {}
final class MeloNXRuntimeAPI {
    let session=SessionAPI()
    // Every construction is a load of MeloNXCore in production (the plugin's ensureRuntime).
    static var constructed=0
    init(library:URL,frameworks:URL,root:URL,moltenVk:Int32=0) throws { MeloNXRuntimeAPI.constructed += 1 }
    func content(path:String="",operation:Int32) throws -> [String:Any] {
        if operation == 9 { Probe.setJournal(path) }
        return operation == 8 ? ["success":true,"titleId":"0100AAAA00000000"] : ["success":true]
    }
    func diagnostics() -> [String:Any] { Probe.snapshot() }
    func resetDiagnosticsCache() {}
    func memorySnapshot() -> [String:Any] { [:] }
    func contentProgress() -> Int32 { 0 }
    func cancelContent() {}
    func prepareGraphics(_ settings:[String:Any],universalJit:Bool) throws {}
    func prepareJit() throws {}
}
final class MeloNXSessionHost {
    var isSessionActive=false
    init(api:SessionAPI) {}
}
final class MeloNXMetalSessionViewController:UIViewController {
    let host:MeloNXSessionHost
    let beforeRun:()->Bool
    let firstFrame:()->Void
    let finished:(Result<Void,MeloNXHostError>)->Void
    var hasSkin:Bool { false }
    var skinOrientationMask:UIInterfaceOrientationMask { .landscape }
    init(host:MeloNXSessionHost,game:URL,locale:String,runtime:MeloNXRuntimeAPI,titleID:String?,settings:[String:Any] = [:],
         saveSettings:@escaping([String:Any],@escaping(Bool)->Void)->Void = {_,done in done(false)},
         bridgeInvoke:((String,[String:Any],@escaping(Any?)->Void)->Void)? = nil,
         beforeRun:@escaping()->Bool,firstFrame:@escaping()->Void,
         finished:@escaping(Result<Void,MeloNXHostError>)->Void) {
        self.host=host;self.beforeRun=beforeRun;self.firstFrame=firstFrame;self.finished=finished
        super.init(nibName:nil,bundle:nil);modalPresentationStyle = .fullScreen
    }
    required init?(coder:NSCoder) { fatalError() }
    override func viewDidAppear(_ animated:Bool) {
        super.viewDidAppear(animated)
        guard beforeRun() else { return }
        Probe.starts += 1;host.isSessionActive=true
        // The real controller binds in SessionHost.prepared before native run.
        // This explicit session double exposes the same generation boundary.
        MeloNXStdioCapture.bindGeneration(Int64(Probe.starts),context:MeloNXStdioCapture.sessionContext)
        // Explicit guest-frame double, not a graphics/gameplay claim.
        firstFrame()
    }
    func requestClose() {
        Probe.finalPerformance()
        host.isSessionActive=false
        dismiss(animated:false) { self.finished(.success(())) }
    }
}

final class MeloNXMemoryLease {
    static let shared=MeloNXMemoryLease()
    var retained=false
    func snapshot()->[String:Any] { ["donorState":retained ? "retained":"off"] }
    func prepare(runtime:MeloNXRuntimeAPI,enabled:Bool,isCurrent:@escaping()->Bool) throws {
        if retained {throw MeloNXHostError.load("Retained donor reservation fixture")}
    }
    var isRetained:Bool { retained }
    @discardableResult func retire(runtime:MeloNXRuntimeAPI, reason:String = "")->Bool {true}
}
func MeloNXMemorySnapshot() -> NSDictionary { [:] }
enum MeloNXSkinOverlay { static func clearImageCache() {} }
enum MeloNXMemoryBreakdown {
    static func zones() -> String { "-" }
    static func describe(seconds: Int, mayWalk: () -> Bool = { true }) -> String { "t=\(seconds)" }
}

// The engine call class (MeloNXPerfJournal.swift) runs the call on a user-interactive thread; this fixture checks
// presentation and registration only, so the call runs in place.
enum MeloNXEngineCallClass {
    static func interactive<T>(_ call: () -> T) -> T { call() }
}
