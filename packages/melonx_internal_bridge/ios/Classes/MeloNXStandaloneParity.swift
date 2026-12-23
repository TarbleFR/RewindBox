import Foundation
import Darwin
#if os(iOS) && canImport(MetricKit)
import MetricKit
#endif
#if canImport(rewind_translation)
import rewind_translation
#endif

// Host behaviour carried over from the standalone MeloNX app.

// Standalone MeloNX writes the process's stdout and stderr to its own log file
// (RyujinxController.redirectStdIOToFile). MoltenVK reports there, including
// "Resumed VkDevice after MTLCommandBuffer ... failed", which RewindBox's
// journal never saw. While a MeloNX session runs, stderr is teed into its classified log
// as "[MeloNX:stderr]" lines and still reaches the original stderr. Lines are
// written directly (no NSLog, no Flutter hop), bounded per session.
// While fd 2 is a pipe, NSLog copies its messages there too, and .NET's
// Console (Ryujinx's console log target: stubs, info) goes through NSLog on
// iOS. Those lines carry this process's NSLog banner and get a budget of
// their own, so they never crowd out MoltenVK's direct writes. An NSLog message
// already copied (a stub logged every frame) is counted, not copied again; the
// most repeated ones are listed at the end.
enum MeloNXStdioCapture {
    static let lineLimit = 2000
    static let nslogLineLimit = 500
    static let hidLineLimit = 64
    static let repeatLimit = 256
    private static let lock = NSLock()
    private static var journal: String?
    private static var savedStderr: Int32 = -1

    // This lock must remain distinct from capture's lock. end() flushes stderr
    // while holding capture's lock, and a full pipe must still be drained by
    // pump -> appendLine. appendLine NEVER acquires the capture lock.
    private static let routeLock = NSLock()
    private static let appendLock = NSLock()
    private static var diagnosticsDirectory: URL?
    private static var pendingContext: [String:String] = [:]
    private static var contexts: [Int64:[String:String]] = [:]
    // MeloNXLiveCapture's copy of every journal line for a computer on the local network (nil: none). The closure only
    // queues the line and never blocks; it is called outside this file's locks.
    private static var liveTee: ((String) -> Void)?
    private static var liveWanted: (() -> Bool)?
    static func setLiveTee(_ tee: ((String) -> Void)?, wanted: (() -> Bool)? = nil) {
        routeLock.lock(); liveTee = tee; liveWanted = wanted; routeLock.unlock()
    }
    /// A line that is in no journal file of this writer (the engine keeps its own): built and queued only while a
    /// computer is listening.
    static func forwardLive(_ line: () -> String?) {
        routeLock.lock(); let tee = liveTee; let wanted = liveWanted; routeLock.unlock()
        guard let tee, wanted?() == true, let text = line() else { return }
        tee(text)
    }

    static func configureDiagnostics(directory: URL) throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        routeLock.lock(); diagnosticsDirectory = directory; routeLock.unlock()
        armCrashJournal()
        // How the previous process's game session ended, and the system's own exit reports (MeloNXSessionExit).
        MeloNXSessionExit.reportPrevious(directory:directory, crashJournal:crashJournalPath)
        #if os(iOS) && canImport(MetricKit)
        MeloNXSessionExit.subscribeSystemReports(crashJournal:crashJournalPath)
        #endif
    }
    private static func diagnosticPath(_ name: String) -> String? {
        routeLock.lock(); defer { routeLock.unlock() }
        return diagnosticsDirectory?.appendingPathComponent(name).path
    }
    // MeloNX-crash.log (MeloNXCrashJournal): fatal signals and exit() of the process, next to the other journals.
    static var crashJournalPath: String? {
        if let path = diagnosticPath("MeloNX-crash.log") { return path }
        lock.lock(); defer { lock.unlock() }
        return journal.map { URL(fileURLWithPath:$0).deletingLastPathComponent().appendingPathComponent("MeloNX-crash.log").path }
    }
    static var coreJournalPath: String? {
        if let path = diagnosticPath("MeloNX-core.log") { return path }
        lock.lock(); defer { lock.unlock() }; return journal
    }
    static func prepareSession(titleID: String?, info: [String:Any], identity: [String:Any]) {
        let core = identity["sourceCoreIdentity"] as? [String:Any] ?? [:]
        let context: [String:String] = ["session":UUID().uuidString,
            "pid":String(ProcessInfo.processInfo.processIdentifier),
            "titleId":titleID ?? "unavailable", "console":"Switch",
            "build":info["CFBundleVersion"] as? String ?? "unavailable",
            "version":info["CFBundleShortVersionString"] as? String ?? "unavailable",
            "coreSource":core["host"] as? String ?? "unavailable",
            "coreSHA256":core["sha256"] as? String ?? "unavailable"]
        routeLock.lock(); pendingContext = context; routeLock.unlock()
        noteCrashJournal(context)
    }
    // The journal's fatal-signal handlers are installed when this framework loads, before any engine; its file opens
    // here, once the diagnostics directory is known (once per process; a no-op in a build without the journal).
    static func armCrashJournal() {
        if let path = crashJournalPath { MeloNXCrashJournalLink.install(path) }
    }
    // The session a later MeloNX-crash.log record belongs to (no-op until the journal is armed).
    static func noteCrashJournal(_ context: [String:String]) {
        let note = "session \(context["session"] ?? "-") title \(context["titleId"] ?? "-") build \(context["build"] ?? "-")" +
            " core \(String((context["coreSHA256"] ?? "-").prefix(12)))"
        MeloNXCrashJournalLink.note(note)
    }
    static var sessionContext: [String:String] {
        routeLock.lock(); defer { routeLock.unlock() }; return pendingContext
    }
    static func bindGeneration(_ generation: Int64, context: [String:String]) {
        var owned = context; owned["generation"] = String(generation)
        routeLock.lock(); defer { routeLock.unlock() }
        contexts[generation] = owned
        for old in contexts.keys.sorted().dropLast(8) { contexts.removeValue(forKey:old) }
    }
    static func context(generation: Int64) -> [String:String] {
        routeLock.lock(); defer { routeLock.unlock() }
        return contexts[generation] ?? ["generation":String(generation),
            "pid":String(ProcessInfo.processInfo.processIdentifier), "context":"unavailable"]
    }
    static func contextualLine(_ text: String, context: [String:String]) -> String {
        guard !context.isEmpty else { return text }
        var fields = context
        fields["timestamp"] = ISO8601DateFormatter().string(from:Date())
        guard let data = try? JSONSerialization.data(withJSONObject:fields,options:[.sortedKeys]),
              let value = String(data:data,encoding:.utf8) else { return text }
        return text + " context=" + value
    }

    static func configure(path: String) {
        guard path.hasPrefix("/"), URL(fileURLWithPath:path).lastPathComponent == "app.log" else { return }
        lock.lock(); journal = path; lock.unlock()
    }
    static var journalPath: String? {
        if let path = diagnosticPath("MeloNX-performance.log") { return path }
        lock.lock(); defer { lock.unlock() }; return journal
    }

    static func begin() {
        lock.lock(); defer { lock.unlock() }
        guard savedStderr < 0, let journal = diagnosticPath("MeloNX-stderr.log") ?? journal else { return }
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return }
        let saved = dup(STDERR_FILENO)
        let mirror = saved >= 0 ? dup(saved) : -1
        guard saved >= 0, mirror >= 0, dup2(fds[1], STDERR_FILENO) >= 0 else {
            for fd in [fds[0], fds[1], saved, mirror] where fd >= 0 { close(fd) }
            return
        }
        close(fds[1])
        savedStderr = saved
        let source = fds[0]
        // A fatal signal drains what is still in the pipe into MeloNX-crash.log.
        MeloNXCrashJournalLink.setStderrSource(source)
        var context = sessionContext
        if diagnosticPath("MeloNX-stderr.log") != nil {
            context["capture"] = UUID().uuidString
            context["pid"] = String(ProcessInfo.processInfo.processIdentifier)
        } else { context = [:] }
        let capturedContext = context
        let thread = Thread { MeloNXStdioCapture.pump(source, mirror: mirror, journal: journal, context:capturedContext) }
        thread.name = "RewindBox.MeloNX.Stderr"
        // Above the writers' default, so little is left in the pipe if the
        // process ends abruptly.
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    // Restoring fd 2 drops the pipe's last writer: the pump drains and stops.
    static func end() {
        lock.lock(); defer { lock.unlock() }
        guard savedStderr >= 0 else { return }
        MeloNXCrashJournalLink.setStderrSource(-1)
        fflush(stderr)
        dup2(savedStderr, STDERR_FILENO)
        close(savedStderr)
        savedStderr = -1
    }

    private static func pump(_ source: Int32, mirror: Int32, journal: String, context: [String:String]) {
        var pending = [UInt8](), buffer = [UInt8](repeating:0, count:4096)
        var lines = 0, nslogLines = 0, dropped = 0, repeated = 0
        // The guest's controller setup (Hid SetupNpad/Remap, ServiceHid
        // SetSupportedNpadStyleSet/IdType) comes after the first frame, when
        // the NSLog budget is often spent: up to hidLineLimit such lines are
        // copied past it.
        var hidLines = 0
        var seen = [String:Int](), driverSeen = [String:Int]()
        var driverRepeated = 0
        func record(_ message: String) { append(message, to:journal, context:context) }
        record("capture begin")
        // NSLog may echo MeloNXLaunchJournal's own events to stderr; app.log
        // already has those as [MeloNX:native] lines.
        let echo = Array("[MeloNX:launch]".utf8)
        let banner = Array("\(ProcessInfo.processInfo.processName)[\(getpid()):".utf8)
        func emit(_ bytes: ArraySlice<UInt8>) {
            guard !bytes.isEmpty, !contains(bytes, echo) else { return }
            if let start = index(of:banner, in:bytes.prefix(96)) {
                // The message follows the banner's "[pid:tid] " and Ryujinx's own
                // clock ("00:00:00.715 "); both timestamps vary between repeats.
                let body = index(of:Array("] ".utf8), in:bytes[start...]).map { bytes[($0 + 2)...] } ?? bytes
                let message = String(decoding:dropClock(body).prefix(512), as:UTF8.self)
                if let count = seen[message] { seen[message] = count + 1; repeated += 1; return }
                if seen.count < repeatLimit { seen[message] = 0 }
                if nslogLines >= nslogLineLimit, hidLines < hidLineLimit, message.contains("{Hid}") || message.contains("| Hid ") { hidLines += 1 }
                else {
                    guard nslogLines < nslogLineLimit else { dropped += 1; return }
                    nslogLines += 1
                }
            } else {
                let message = String(decoding:bytes.prefix(2048),as:UTF8.self)
                if message.hasPrefix("[mvk-error]") || message.hasPrefix("[mvk-warn]") {
                    if let previous = driverSeen[message] {
                        let count = previous + 1
                        driverSeen[message] = count; driverRepeated += 1
                        if count & (count - 1) == 0 { record("driver repeated \(count) times: \(message)") }
                        return
                    }
                    if driverSeen.count < repeatLimit { driverSeen[message] = 1 }
                }
                guard lines < lineLimit else { dropped += 1; return }
                lines += 1
            }
            record(String(decoding:bytes.prefix(2048), as:UTF8.self))
        }
        while true {
            let count = read(source, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { break }
            _ = buffer.withUnsafeBytes { write(mirror, $0.baseAddress, count) }
            pending.append(contentsOf:buffer[0..<count])
            while let newline = pending.firstIndex(of:0x0a) {
                emit(pending[..<newline])
                pending.removeSubrange(...newline)
            }
            if pending.count > 2048 { emit(pending[...]); pending.removeAll() }
        }
        if !pending.isEmpty { emit(pending[...]) }
        let most = seen.filter { $0.value > 0 }.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        for (message, count) in most.prefix(10) { record("repeated \(count) more times: \(message)") }
        if driverRepeated > 0 { record("driver repeated total \(driverRepeated)") }
        record("capture end: \(lines) lines, \(nslogLines) NSLog lines, \(repeated) repeats, \(dropped) not copied")
        close(source); close(mirror)
    }

    // Drops a leading "hh:mm:ss.fff " (Ryujinx's DefaultLogFormatter clock).
    private static func dropClock(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var index = bytes.startIndex, colons = 0
        while index < bytes.endIndex, index - bytes.startIndex < 20 {
            let byte = bytes[index]
            if byte == 0x20 { return colons == 2 ? bytes[(index + 1)...] : bytes }
            if byte == 0x3a { colons += 1 } else if byte != 0x2e && !(0x30...0x39).contains(byte) { return bytes }
            index += 1
        }
        return bytes
    }

    private static func contains(_ bytes: ArraySlice<UInt8>, _ needle: [UInt8]) -> Bool {
        index(of:needle, in:bytes) != nil
    }

    private static func index(of needle: [UInt8], in bytes: ArraySlice<UInt8>) -> Int? {
        guard bytes.count >= needle.count else { return nil }
        var start = bytes.startIndex
        while start + needle.count <= bytes.endIndex {
            if bytes[start..<start + needle.count].elementsEqual(needle) { return start }
            start += 1
        }
        return nil
    }

    private static func append(_ text: String, to path: String, context: [String:String] = [:]) {
        let safe = text
            .replacingOccurrences(of:"(?i)\\b[0-9a-f]{32,}\\b", with:"[redacted]", options:.regularExpression)
            .replacingOccurrences(of:"(?im)^\\s*[a-z0-9_]+\\s*=\\s*[^\\r\\n]+", with:"[redacted key entry]", options:.regularExpression)
        appendLine(contextualLine("[MeloNX:stderr] " + safe,context:context), to:path)
    }

    // O_APPEND per complete line. Canonical logs rotate to one previous file;
    // the compatibility app.log route retains its historical size cap.
    @discardableResult
    static func appendLine(_ text: String, to path: String, limit: Int64 = 5 * 1024 * 1024) -> Bool {
        let line = Array((text + "\n").utf8)
        guard Int64(line.count) <= limit else { return false }
        routeLock.lock()
        let tee = liveTee
        let categorized = diagnosticsDirectory.map { directory in
            URL(fileURLWithPath:path).deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL &&
            ["MeloNX-stderr.log", "MeloNX-performance.log"].contains(URL(fileURLWithPath:path).lastPathComponent)
        } ?? false
        routeLock.unlock()
        tee?(text)
        appendLock.lock(); defer { appendLock.unlock() }
        if categorized,
           let size = (try? FileManager.default.attributesOfItem(atPath:path)[.size]) as? NSNumber,
           size.int64Value + Int64(line.count) > limit {
            guard rename(path,path + ".previous") == 0 else { return false }
        }
        let fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, Int64(info.st_size) < limit else { return false }
        var offset = 0
        while offset < line.count {
            let count = line.withUnsafeBytes { write(fd, $0.baseAddress!.advanced(by:offset), line.count - offset) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }
}

// Priority of the thread that runs the engine (MeloNXSessionHost's session
// queue, user-initiated). Standalone MeloNX starts emulation on a plain
// Thread at default QoS. 0 keeps RewindBox's, 1 lowers the thread to default
// QoS right before the engine runs, so threads it creates may follow; the
// performance journal shows each thread's priority. Applies at the next game.
enum MeloNXEmulationPriority {
    static let key = "RewindBoxMeloNXEmulationPriority"
    private static let lock = NSLock()
    private static var current: Int32?

    static var preferred: Int32 {
        get { UserDefaults.standard.string(forKey:key) == "standalone" ? 1 : 0 }
        set { UserDefaults.standard.set(newValue == 1 ? "standalone" : "rewindbox", forKey:key) }
    }
    /// The choice applied when the running game started; nil before any.
    static var applied: Int32? { lock.lock(); defer { lock.unlock() }; return current }

    /// On the thread that runs the engine: the pthread status (0 when
    /// nothing changes) and the QoS class now in effect.
    static func applyToCurrentThread() -> (status: Int32, qos: qos_class_t) {
        let choice = preferred
        let status = choice == 1 ? pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT, 0) : 0
        lock.lock(); current = status == 0 ? choice : 0; lock.unlock()
        return (status, qos_class_self())
    }

    static func name(_ qos: qos_class_t) -> String {
        switch qos {
        case QOS_CLASS_USER_INTERACTIVE: return "user-interactive"
        case QOS_CLASS_USER_INITIATED: return "user-initiated"
        case QOS_CLASS_DEFAULT: return "default"
        case QOS_CLASS_UTILITY: return "utility"
        case QOS_CLASS_BACKGROUND: return "background"
        default: return "unspecified (\(qos))"
        }
    }
}

// Which MoltenVK the engine loads for this process. One MoltenVK for every
// title and no player choice (maintainer, 3 Nov 2026): 1, the latest MoltenVK
// (MeloNXMoltenVKStandalone.framework, Khronos v1.4.2 rebuilt from source, see
// build-utils/melonx/moltenvk-rebuild.json). 0, RewindBox's source-built
// Khronos v1.3.0, is only the fallback after the private frameworks failed to
// load with 1 (written by the plugin and journaled, for the running build); a
// choice stored by the former menu ("rewindbox") no longer applies.
enum MeloNXMoltenVKChoice {
    static let key = "RewindBoxMeloNXMoltenVK"
    static let names: [Int32: String] = [0: "RewindBox 1.3.0 (fallback)", 1: "MoltenVK 1.4.2"]

    // The fallback holds for this build only: the next IPA tries the latest again.
    private static var build: String { Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "" }

    static var preferred: Int32 {
        get { UserDefaults.standard.string(forKey:key) == "fallback " + build ? 0 : 1 }
        set { UserDefaults.standard.set(newValue == 0 ? "fallback " + build : "latest", forKey:key) }
    }

    static func available(_ variant: Int32, frameworks: URL) -> Bool {
        let name = variant == 0 ? "MeloNXMoltenVK" : "MeloNXMoltenVKStandalone"
        return FileManager.default.fileExists(atPath:frameworks.appendingPathComponent("\(name).framework/\(name)").path)
    }
}

// MeloNXCrashJournal (C, same pod) resolved at run time: this file is also compiled alone by host tests, where the
// journal is absent and every call is a no-op. The pod exports the three functions (MeloNXCrashJournal.m).
enum MeloNXCrashJournalLink {
    private typealias Install = @convention(c) (UnsafePointer<CChar>?) -> Void
    private typealias Source = @convention(c) (Int32) -> Void
    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) }
    private static let installFunction = symbol("MeloNXCrashJournalInstall").map { unsafeBitCast($0, to: Install.self) }
    private static let sourceFunction = symbol("MeloNXCrashJournalSetStderrSource").map { unsafeBitCast($0, to: Source.self) }
    private static let noteFunction = symbol("MeloNXCrashJournalNote").map { unsafeBitCast($0, to: Install.self) }
    static func install(_ path: String) { path.withCString { installFunction?($0) } }
    static func setStderrSource(_ fd: Int32) { sourceFunction?(fd) }
    static func note(_ text: String) { text.withCString { noteFunction?($0) } }
}

// How a game session ended, written by the app itself (MeloNX-crash.log).
//
// IPA 771, Hogwarts Legacy: the session ended in the castle grounds with no fatal signal and no last line; the player
// sees the app restart and go to the background, and the phone's analytics hold no JetsamEvent report. Nothing in the
// journals said why. So:
// - while a session runs, a small file (MeloNX-session-open.json, next to the journals) holds its identity and, every
//   2 s, its last second: footprint/headroom/device/donors, whether the app was in the foreground or the background
//   (and since when), the memory warnings so far, the last stalled engine call;
// - a session that ends normally removes it (the journal's stop);
// - at the next launch (when the diagnostics directory is configured) a file still there means the process was ended
//   during that session: one "[MeloNX:crash] previous session ..." line says when, in which state, and whether this
//   journal recorded a fatal signal or an exit call for that process;
// - on iOS, MetricKit's reports (the system's own exit counts by reason: memory pressure, memory limit, watchdog,
//   crash, and its crash and hang diagnostics) are written as "[MeloNX:crash] metrickit ..." lines when iOS delivers
//   them (at the next launch for diagnostics, about once a day for exit counts).
// Measurement only: nothing here changes a session.
enum MeloNXSessionExit {
    static let fileName = "MeloNX-session-open.json"
    static let backgroundName = Notification.Name("UIApplicationDidEnterBackgroundNotification")
    static let foregroundName = Notification.Name("UIApplicationWillEnterForegroundNotification")

    private static let lock = NSLock()
    // Confined to the lock.
    private static var markerPath: String?
    private static var markerOwner: UUID?
    private static var record: [String: String] = [:]
    private static var lastWrite = 0.0
    private static var started = 0.0
    private static var warnings = 0
    private static var observers: [NSObjectProtocol] = []

    /// When a session's journal starts (MeloNXPerfJournal.start): the session is open until `end`.
    static func begin(journalPath: String, context: [String: String], owner: UUID) {
        let path = URL(fileURLWithPath: journalPath).deletingLastPathComponent().appendingPathComponent(fileName).path
        lock.lock()
        markerPath = path
        markerOwner = owner
        let previousObservers = observers
        observers = []
        started = ProcessInfo.processInfo.systemUptime
        warnings = 0
        record = ["session": context["session"] ?? "-", "pid": String(ProcessInfo.processInfo.processIdentifier),
                  "titleId": context["titleId"] ?? "-", "build": context["build"] ?? "-",
                  "startedAt": ISO8601DateFormatter().string(from: Date()), "seconds": "0", "state": "foreground"]
        writeLocked(force: true)
        lock.unlock()
        let center = NotificationCenter.default
        previousObservers.forEach { center.removeObserver($0) }
        let tokens = [
            center.addObserver(forName: backgroundName, object: nil, queue: nil) { _ in state("background", owner: owner) },
            center.addObserver(forName: foregroundName, object: nil, queue: nil) { _ in state("foreground", owner: owner) },
            center.addObserver(forName: Notification.Name("UIApplicationDidReceiveMemoryWarningNotification"), object: nil, queue: nil) { _ in warning(owner: owner) },
        ]
        lock.lock()
        let current = markerOwner == owner
        if current { observers = tokens }
        lock.unlock()
        if !current { tokens.forEach { center.removeObserver($0) } }
    }

    /// Every journal second: the last known state, written at most every 2 s.
    static func update(seconds: Int, memory: String?, owner: UUID, stall: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        guard markerOwner == owner else { return }
        record["seconds"] = String(seconds)
        if let memory { record["memory"] = memory }
        if let stall { record["stall"] = stall }
        record["lastAt"] = ISO8601DateFormatter().string(from: Date())
        writeLocked(force: false)
    }

    /// The session ended normally (the journal's stop): nothing to report at the next launch.
    static func end(owner: UUID) {
        lock.lock()
        guard markerOwner == owner else { lock.unlock(); return }
        if let path = markerPath { try? FileManager.default.removeItem(atPath: path) }
        markerPath = nil; markerOwner = nil; record = [:]
        let tokens = observers; observers = []
        lock.unlock()
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private static func state(_ value: String, owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard markerOwner == owner else { return }
        let seconds = Int((ProcessInfo.processInfo.systemUptime - started).rounded())
        record["state"] = value
        record["stateSince"] = String(seconds)
        writeLocked(force: true)
    }

    private static func warning(owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        guard markerOwner == owner else { return }
        warnings += 1
        record["memoryWarnings"] = String(warnings)
        record["lastWarningAt"] = String(Int((ProcessInfo.processInfo.systemUptime - started).rounded()))
        writeLocked(force: true)
    }

    private static func writeLocked(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let path = markerPath, force || now - lastWrite >= 2 else { return }
        lastWrite = now
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        // Written whole and renamed into place, so a process ended in the middle leaves the previous version.
        let temporary = path + ".tmp"
        if FileManager.default.createFile(atPath: temporary, contents: data) {
            _ = rename(temporary, path)
        }
    }

    /// At launch, once the diagnostics directory is known: a session the previous process left open is reported in the
    /// crash journal, then forgotten. Returns the line written (nil when there was none).
    @discardableResult
    static func reportPrevious(directory: URL, crashJournal: String?) -> String? {
        let path = directory.appendingPathComponent(fileName).path
        lock.lock()
        guard markerPath != path,
              let data = FileManager.default.contents(atPath: path),
              let previous = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              previous["pid"] != String(ProcessInfo.processInfo.processIdentifier) else {
            lock.unlock()
            return nil
        }
        try? FileManager.default.removeItem(atPath: path)
        lock.unlock()
        let pid = previous["pid"] ?? "-"
        var fatal = false
        if let crashJournal, let text = try? String(contentsOfFile: crashJournal, encoding: .utf8) {
            fatal = text.contains("fatal signal pid \(pid) ") || text.contains("exit() called pid \(pid) ")
        }
        let session: String = previous["session"] ?? "-"
        let title: String = previous["titleId"] ?? "-"
        let build: String = previous["build"] ?? "-"
        let startedAt: String = previous["startedAt"] ?? "-"
        let seconds: String = previous["seconds"] ?? "-"
        let lastAt: String = previous["lastAt"] ?? "-"
        var state: String = "app " + (previous["state"] ?? "-")
        if let since = previous["stateSince"] { state += " since t=" + since }
        var warned: String = "memory warnings " + (previous["memoryWarnings"] ?? "0")
        if let last = previous["lastWarningAt"] { warned += " (last at t=" + last + ")" }
        var parts: [String] = []
        parts.append("previous session " + session + " pid " + pid + " title " + title + " build " + build)
        parts.append("ended without closing: started " + startedAt + ", last second t=" + seconds + " at " + lastAt)
        parts.append(state)
        parts.append(warned)
        if let memory = previous["memory"] { parts.append("last mem=" + memory) }
        if let stall = previous["stall"] { parts.append("last stall " + stall) }
        parts.append(fatal ? "a fatal signal or explicit exit of that process is in this journal"
                           : "no fatal signal or explicit exit recorded for this process; termination reason unknown")
        let line = "[MeloNX:crash] " + parts.joined(separator: "; ")
        if let crashJournal {
            _ = MeloNXStdioCapture.appendLine(line, to: crashJournal)
        }
        return line
    }

    #if os(iOS) && canImport(MetricKit)
    private static var subscriber: AnyObject?

    /// At launch: the system's own reports, written to the crash journal as iOS delivers them.
    static func subscribeSystemReports(crashJournal: String?) {
        guard let crashJournal else { return }
        lock.lock(); defer { lock.unlock() }
        guard subscriber == nil else { return }
        let reports = SystemReports(path: crashJournal)
        subscriber = reports
        MXMetricManager.shared.add(reports)
        if #available(iOS 14.0, *) { reports.didReceive(MXMetricManager.shared.pastDiagnosticPayloads) }
    }

    private final class SystemReports: NSObject, MXMetricManagerSubscriber {
        let path: String
        init(path: String) { self.path = path }

        func didReceive(_ payloads: [MXMetricPayload]) {
            for payload in payloads {
                let range = Self.range(payload.timeStampBegin, payload.timeStampEnd)
                #if canImport(rewind_translation)
                if !RBLiveTelemetryClaimMetricKitFingerprint("melonx:metric:\(range)") {
                    continue
                }
                #endif
                var line = "[MeloNX:crash] metrickit exits \(range)"
                if #available(iOS 14.0, *), let exits = payload.applicationExitMetrics {
                    let f = exits.foregroundExitData, b = exits.backgroundExitData
                    var counts: [String] = []
                    counts.append("foreground: normal \(f.cumulativeNormalAppExitCount)")
                    counts.append("memory limit \(f.cumulativeMemoryResourceLimitExitCount)")
                    counts.append("watchdog \(f.cumulativeAppWatchdogExitCount)")
                    counts.append("abnormal \(f.cumulativeAbnormalExitCount)")
                    counts.append("bad access \(f.cumulativeBadAccessExitCount)")
                    counts.append("illegal instruction \(f.cumulativeIllegalInstructionExitCount)")
                    counts.append("background: normal \(b.cumulativeNormalAppExitCount)")
                    counts.append("memory pressure \(b.cumulativeMemoryPressureExitCount)")
                    counts.append("memory limit \(b.cumulativeMemoryResourceLimitExitCount)")
                    counts.append("watchdog \(b.cumulativeAppWatchdogExitCount)")
                    counts.append("suspended with locked file \(b.cumulativeSuspendedWithLockedFileExitCount)")
                    counts.append("background task timeout \(b.cumulativeBackgroundTaskAssertionTimeoutExitCount)")
                    counts.append("CPU limit \(b.cumulativeCPUResourceLimitExitCount)")
                    counts.append("abnormal \(b.cumulativeAbnormalExitCount)")
                    line += "; " + counts.joined(separator: ", ")
                } else {
                    line += "; no exit counts"
                }
                if let peak = payload.memoryMetrics?.peakMemoryUsage {
                    line += "; peak memory \(Int(peak.converted(to: .megabytes).value)) MB"
                }
                _ = MeloNXStdioCapture.appendLine(line + "; deferred=1 attached_to_frame=0", to: path)
            }
        }

        @available(iOS 14.0, *)
        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            for payload in payloads {
                let range = Self.range(payload.timeStampBegin, payload.timeStampEnd)
                for (idx, crash) in (payload.crashDiagnostics ?? []).enumerated() {
                    #if canImport(rewind_translation)
                    if !RBLiveTelemetryClaimMetricKitFingerprint("melonx:crash:\(range):\(idx)") {
                        continue
                    }
                    #endif
                    var line = "[MeloNX:crash] metrickit crash \(range)"
                    if let type = crash.exceptionType { line += "; exception type \(type)" }
                    if let code = crash.exceptionCode { line += "; code \(code)" }
                    if let signal = crash.signal { line += "; signal \(signal)" }
                    if let reason = crash.terminationReason { line += "; termination \(reason.prefix(300))" }
                    if let region = crash.virtualMemoryRegionInfo { line += "; region \(region.prefix(200))" }
                    _ = MeloNXStdioCapture.appendLine(line + "; deferred=1 attached_to_frame=0", to: path)
                }
                for (idx, hang) in (payload.hangDiagnostics ?? []).enumerated() {
                    #if canImport(rewind_translation)
                    if !RBLiveTelemetryClaimMetricKitFingerprint("melonx:hang:\(range):\(idx)") {
                        continue
                    }
                    #endif
                    let seconds = hang.hangDuration.converted(to: .seconds).value
                    _ = MeloNXStdioCapture.appendLine("[MeloNX:crash] metrickit hang \(range); \(String(format: "%.1f", seconds)) s; deferred=1 attached_to_frame=0", to: path)
                }
                for (idx, cpu) in (payload.cpuExceptionDiagnostics ?? []).enumerated() {
                    #if canImport(rewind_translation)
                    if !RBLiveTelemetryClaimMetricKitFingerprint("melonx:cpu:\(range):\(idx)") {
                        continue
                    }
                    #endif
                    let seconds = cpu.totalCPUTime.converted(to: .seconds).value
                    _ = MeloNXStdioCapture.appendLine("[MeloNX:crash] metrickit cpu exception \(range); \(String(format: "%.0f", seconds)) s of CPU; deferred=1 attached_to_frame=0", to: path)
                }
            }
        }

        private static func range(_ begin: Date, _ end: Date) -> String {
            let format = ISO8601DateFormatter()
            return format.string(from: begin) + ".." + format.string(from: end)
        }
    }
    #endif
}
