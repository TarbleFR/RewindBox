import Flutter
import UIKit
import UniformTypeIdentifiers
import AVFoundation
import AuthenticationServices

/// Lets NeoStation pick a folder exposed by another app (e.g. RetroArch,
/// which shows up under "On My iPhone > RetroArch" in the Files app) via
/// the system document picker, and keeps that access valid across app
/// relaunches using a security-scoped bookmark.
///
/// Why this exists: iOS sandboxes every app from every other app's storage.
/// A path picked via UIDocumentPickerViewController is only guaranteed
/// accessible for the picking session unless you persist a *security-scoped
/// bookmark* and re-resolve + re-activate it (startAccessingSecurityScopedResource)
/// on every subsequent launch. That's exactly what this plugin does, so
/// NeoStation can scan RetroArch's own ROM folder in place instead of
/// copying files into its own sandbox.
public class ExternalFolderAccessPlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate,
    UIDocumentInteractionControllerDelegate, UIAdaptivePresentationControllerDelegate,
    ASWebAuthenticationPresentationContextProviding
{
    private enum PendingPickerMode {
        case folder
        case exportFile
    }

    private var pendingResult: FlutterResult?
    private var pendingPickerMode: PendingPickerMode = .folder
    private var activeWebAuthSession: ASWebAuthenticationSession?
    /// The folder each bookmark slot currently holds open. Resolving a slot
    /// again starts a new access before the previous one is released, so the
    /// folder stays readable and the accesses do not pile up.
    private var activeFolders: [String: URL] = [:]
    private var channel: FlutterMethodChannel?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var audioSessionKnownActive = false
    private var melonxOwnsAudioSession = false
    /// Dedicated serial queue for blocking AVAudioSession IPC (`mediaserverd`)
    /// requested from Dart, keeping Flutter's merged UI/platform thread free.
    private static let audioSessionQueue = DispatchQueue(
        label: "com.rewindbox.audioSession",
        qos: .userInitiated
    )
    /// Dedicated serial queue for NSFileCoordinator I/O against iCloud Drive
    /// and Google Drive folders exposed via the Files app.
    private static let cloudIOQueue = DispatchQueue(
        label: "com.rewindbox.cloudIO",
        qos: .userInitiated
    )
    private let retroArchHandoff = RetroArchURLHandoff()
    private var retroArchBackgroundTask = UIBackgroundTaskIdentifier.invalid
    private var incomingUrlReady = false
    private var pendingIncomingUrls: [String] = []

    /// Bookmarks are stored per-emulator so several external folders can be
    /// linked side by side (RetroArch's, ARMSX2's, ...) instead of the one
    /// global slot this plugin originally had. The historical key is reused
    /// verbatim for the "retroarch" bookmark, so a folder linked before
    /// multi-bookmark support survives the upgrade with no migration step.
    private static let legacyBookmarkDefaultsKey = "external_folder_access.bookmark"
    private static let defaultBookmarkKey = "retroarch"

    /// The bookmark key the in-flight document picker will store under.
    /// Captured when the pick starts because UIDocumentPickerDelegate's
    /// callback carries no context of its own.
    private var pendingBookmarkKey: String = ExternalFolderAccessPlugin.defaultBookmarkKey

    private static func bookmarkDefaultsKey(for key: String) -> String {
        return key == defaultBookmarkKey
            ? legacyBookmarkDefaultsKey
            : "\(legacyBookmarkDefaultsKey).\(key)"
    }

    /// Reads the optional "key" argument, falling back to the default so a
    /// call made without one behaves exactly as it did before.
    private static func bookmarkKey(from call: FlutterMethodCall) -> String {
        guard let args = call.arguments as? [String: Any],
            let key = args["key"] as? String,
            !key.isEmpty
        else {
            return defaultBookmarkKey
        }
        return key
    }

    // Held as a property, not a local var — UIDocumentInteractionController
    // must stay alive for the duration of its menu/preview, and a local
    // variable would be deallocated the moment the calling function returns.
    private var documentInteractionController: UIDocumentInteractionController?

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "neostation/external_folder_access",
            binaryMessenger: registrar.messenger()
        )
        let instance = ExternalFolderAccessPlugin()
        instance.channel = channel
        instance.installAudioSessionObservers()
        registrar.addMethodCallDelegate(instance, channel: channel)
        // Lets this plugin receive application(_:open:options:) callbacks —
        // needed to catch RetroArch calling back into neostation://... See
        // the method below and RetroArchLibraryService on the Dart side.
        registrar.addApplicationDelegate(instance)
    }

    /// Called by iOS when another app (or Safari) opens a URL registered to
    /// this app's CFBundleURLTypes — specifically, RetroArch's library
    /// export protocol calling back via
    /// neostation://retroarch?games=<base64url>. Forwards the URL to Dart
    /// as a method call on the same channel, rather than pulling in the
    /// third-party app_links package for what's otherwise a single simple
    /// callback.
    public func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        if incomingUrlReady {
            channel?.invokeMethod("onIncomingUrl", arguments: url.absoluteString)
        } else {
            // Flutter may still be restoring storage after a cold callback.
            // Do not discard the URL before its Dart listener is installed.
            if pendingIncomingUrls.count == 16 { pendingIncomingUrls.removeFirst() }
            pendingIncomingUrls.append(url.absoluteString)
        }
        return true
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "deleteGameFile":
            guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
                result(FlutterError(code: "INVALID_PATH", message: "A game path is required", details: nil))
                return
            }
            deleteGameFile(path: path, result: result)
        case "pickAndBookmarkFolder":
            pickFolder(key: Self.bookmarkKey(from: call), result: result)
        case "resolveBookmarkedFolder":
            resolveBookmarkedFolder(key: Self.bookmarkKey(from: call), result: result)
        case "clearBookmark":
            clearBookmark(key: Self.bookmarkKey(from: call), result: result)
        case "moveBookmark":
            moveBookmark(call: call, result: result)
        case "coordinatedInspectFile":
            coordinatedInspectFile(call: call, result: result)
        case "coordinatedReplaceFile":
            coordinatedReplaceFile(call: call, result: result)
        case "coordinatedCopyOutFile":
            coordinatedCopyOutFile(call: call, result: result)
        case "coordinatedDeleteFile":
            coordinatedDeleteFile(call: call, result: result)
        case "exportFile":
            exportFile(call: call, result: result)
        case "authenticateWebSession":
            authenticateWebSession(call: call, result: result)
        case "openInMenu":
            openInMenu(call: call, result: result)
        case "openRawUrl":
            openRawUrl(call: call, result: result)
        case "openRetroArchUrl":
            openRetroArchUrl(call: call, result: result)
        case "incomingUrlReady":
            incomingUrlReady = true
            let buffered = pendingIncomingUrls
            pendingIncomingUrls.removeAll()
            for url in buffered { channel?.invokeMethod("onIncomingUrl", arguments: url) }
            result(nil)
        case "configureAudioSessionForSilentMode":
            configureAudioSessionForSilentMode(result: result)
        case "openJitRequest":
            openJitRequest(call: call, result: result)
        case "getAppSigningInfo":
            getAppSigningInfo(result: result)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - Pick

    private func openRetroArchUrl(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any]
        let reportErrors = args?["reportErrors"] as? Bool ?? false
        func fail(_ reason: String) {
            NSLog("[RetroArch handoff] %@", reason)
            if reportErrors {
                result(FlutterError(code: "RETROARCH_HANDOFF_FAILED", message: reason, details: nil))
            } else { result(false) }
        }
        guard let args = args,
              let raw = args["url"] as? String, let target = URL(string: raw),
              target.scheme == "retroarch", ["library", "game"].contains(target.host ?? "") else {
            fail("invalid_functional_url")
            return
        }
        guard retroArchBackgroundTask == .invalid else { fail("handoff_already_active"); return }
        let app = UIApplication.shared
        retroArchBackgroundTask = app.beginBackgroundTask(withName: "RetroArch URL handoff") { [weak self] in
            self?.retroArchHandoff.cancel()
        }
        guard retroArchBackgroundTask != .invalid else { fail("background_task_unavailable"); return }
        retroArchHandoff.start(target: target,
            open: { url, completion in
                NSLog("[RetroArch handoff] sending host=%@ state=%ld", url.host ?? "", app.applicationState.rawValue)
                app.open(url, options: [:]) { accepted in
                    NSLog("[RetroArch handoff] transport accepted=%@", accepted ? "true" : "false")
                    completion(accepted)
                }
            },
            schedule: { delay, action in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action) },
            isForeground: { app.applicationState == .active },
            completion: { [weak self] opened in
                if let self = self, self.retroArchBackgroundTask != .invalid {
                    app.endBackgroundTask(self.retroArchBackgroundTask)
                    self.retroArchBackgroundTask = .invalid
                }
                if opened { result(true) }
                else { fail(self?.retroArchHandoff.failureReason ?? "handoff_rejected") }
            })
    }

    /// Answers the pick in flight, once. Every way a pick can end goes
    /// through here: a folder, a failure, a cancel, a sheet pulled down.
    private func finishPick(_ value: Any?) {
        guard let result = pendingResult else { return }
        pendingResult = nil
        pendingPickerMode = .folder
        result(value)
    }

    private func pickFolder(key: String, result: @escaping FlutterResult) {
        if pendingResult != nil {
            if Self.documentPickerIsOnScreen() {
                result(
                    FlutterError(
                        code: "PICKER_BUSY",
                        message: "A folder picker is already open",
                        details: nil
                    )
                )
                return
            }
            // A pick that never got its answer (its sheet went away without
            // a delegate call) is answered as cancelled now: left pending,
            // its Dart caller waited forever and its button stayed disabled.
            finishPick(nil)
        }

        guard let rootVC = Self.topViewController() else {
            result(
                FlutterError(
                    code: "NO_ROOT_VC",
                    message: "No root view controller available to present the picker from",
                    details: nil
                )
            )
            return
        }

        pendingResult = result
        pendingPickerMode = .folder
        pendingBookmarkKey = key

        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
        } else {
            picker = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
        }
        picker.delegate = self
        picker.allowsMultipleSelection = false
        // Pulling the sheet down does not always reach the document picker's
        // own delegate: the presentation delegate answers that case.
        picker.presentationController?.delegate = self

        rootVC.present(picker, animated: true, completion: nil)
    }

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        guard presentationController.presentedViewController is UIDocumentPickerViewController else { return }
        finishPick(nil)
    }

    public func documentPicker(
        _ controller: UIDocumentPickerViewController,
        didPickDocumentsAt urls: [URL]
    ) {
        if pendingPickerMode == .exportFile {
            finishPick(true)
            return
        }

        guard let url = urls.first else {
            finishPick(nil)
            return
        }

        // Bookmark creation itself needs the resource to be accessible;
        // wrap it in a matched start/stop pair even though the picker's
        // returned URL is already scoped for this immediate callback.
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart { url.stopAccessingSecurityScopedResource() }
        }

        do {
            let bookmarkData = try url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(
                bookmarkData,
                forKey: Self.bookmarkDefaultsKey(for: pendingBookmarkKey)
            )
            finishPick(url.path)
        } catch {
            let native = error as NSError
            finishPick(
                FlutterError(
                    code: "BOOKMARK_FAILED",
                    message: error.localizedDescription,
                    details: ["domain": native.domain, "code": native.code]
                )
            )
        }
    }

    public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finishPick(nil)
    }

    // MARK: - Export file & OAuth web authentication

    private func exportFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let sourcePath = args["sourcePath"] as? String,
              !sourcePath.isEmpty else {
            result(
                FlutterError(
                    code: "INVALID_ARGS",
                    message: "sourcePath is required",
                    details: nil
                )
            )
            return
        }
        let sourceURL = URL(fileURLWithPath: sourcePath)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            result(
                FlutterError(
                    code: "FILE_MISSING",
                    message: "Export source file does not exist.",
                    details: nil
                )
            )
            return
        }
        if pendingResult != nil {
            if Self.documentPickerIsOnScreen() {
                result(
                    FlutterError(
                        code: "PICKER_BUSY",
                        message: "A document picker is already open",
                        details: nil
                    )
                )
                return
            }
            finishPick(nil)
        }
        guard let rootVC = Self.topViewController() else {
            result(
                FlutterError(
                    code: "NO_ROOT_VC",
                    message: "No root view controller available to present the exporter from",
                    details: nil
                )
            )
            return
        }
        pendingResult = result
        pendingPickerMode = .exportFile

        let picker: UIDocumentPickerViewController
        if #available(iOS 14.0, *) {
            picker = UIDocumentPickerViewController(forExporting: [sourceURL], asCopy: true)
        } else {
            picker = UIDocumentPickerViewController(url: sourceURL, in: .exportToService)
        }
        picker.delegate = self
        picker.presentationController?.delegate = self
        rootVC.present(picker, animated: true, completion: nil)
    }

    private func authenticateWebSession(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let rawUrl = args["url"] as? String, !rawUrl.isEmpty,
              let callbackScheme = args["callbackScheme"] as? String, !callbackScheme.isEmpty,
              let authURL = URL(string: rawUrl) else {
            result(
                FlutterError(
                    code: "INVALID_ARGS",
                    message: "Valid url and callbackScheme are required",
                    details: nil
                )
            )
            return
        }
        guard activeWebAuthSession == nil else {
            result(
                FlutterError(
                    code: "AUTH_BUSY",
                    message: "An authentication session is already open",
                    details: nil
                )
            )
            return
        }

        let session = ASWebAuthenticationSession(
            url: authURL,
            callbackURLScheme: callbackScheme
        ) { [weak self] callbackURL, error in
            DispatchQueue.main.async {
                self?.activeWebAuthSession = nil
                if let error = error {
                    let nsError = error as NSError
                    if nsError.domain == ASWebAuthenticationSessionErrorDomain &&
                        nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                        result(nil)
                        return
                    }
                    result(
                        FlutterError(
                            code: "AUTH_FAILED",
                            message: nsError.localizedDescription,
                            details: ["domain": nsError.domain, "code": nsError.code]
                        )
                    )
                    return
                }
                result(callbackURL?.absoluteString)
            }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        activeWebAuthSession = session
        if !session.start() {
            activeWebAuthSession = nil
            result(
                FlutterError(
                    code: "AUTH_START_FAILED",
                    message: "Could not start ASWebAuthenticationSession",
                    details: nil
                )
            )
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let window = Self.topViewController()?.view.window {
            return window
        }
        if let window = Self.presentingWindow() {
            return window
        }
        return ASPresentationAnchor()
    }

    // MARK: - Resolve / clear

    /// Resolves the previously-bookmarked folder (if any) and starts
    /// security-scoped access for the remainder of this app session.
    /// Deliberately never calls stopAccessingSecurityScopedResource() here —
    /// NeoStation needs the folder readable for as long as the app runs, and
    /// iOS releases the scope automatically when the process exits.
    private func resolveBookmarkedFolder(key: String, result: @escaping FlutterResult) {
        guard
            let bookmarkData = UserDefaults.standard.data(
                forKey: Self.bookmarkDefaultsKey(for: key)
            )
        else {
            result(nil)
            return
        }

        var isStale = false
        do {
            let url = try URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            guard url.startAccessingSecurityScopedResource() else {
                result(
                    FlutterError(
                        code: "ACCESS_DENIED",
                        message: "startAccessingSecurityScopedResource returned false",
                        details: nil
                    )
                )
                return
            }
            // The slot keeps one access: the one just started. The access it
            // held before is released only now, so the folder never closes.
            if let previous = activeFolders.updateValue(url, forKey: key) {
                previous.stopAccessingSecurityScopedResource()
            }

            // Sideload updates/re-signing can make an otherwise resolvable
            // bookmark stale. Refresh it immediately while the security scope
            // is active so subsequent cold launches keep the same folder grant.
            if isStale {
                do {
                    let refreshedBookmark = try url.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                    UserDefaults.standard.set(
                        refreshedBookmark,
                        forKey: Self.bookmarkDefaultsKey(for: key)
                    )
                } catch {
                    // The currently resolved URL is still usable for this
                    // process. Keep it rather than failing the whole launch;
                    // the next relink can replace the bookmark if necessary.
                    print("ExternalFolderAccess: failed refreshing stale bookmark for \(key): \(error)")
                }
            }
            result(url.path)
        } catch {
            let native = error as NSError
            result(
                FlutterError(
                    code: "RESOLVE_FAILED",
                    message: error.localizedDescription,
                    details: ["domain": native.domain, "code": native.code]
                )
            )
        }
    }

    private func clearBookmark(key: String, result: @escaping FlutterResult) {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkDefaultsKey(for: key))
        if let folder = activeFolders.removeValue(forKey: key) {
            folder.stopAccessingSecurityScopedResource()
        }
        result(nil)
    }

    /// Gives the folder saved under one slot to another slot. The first slot
    /// is left empty; the folder stays open under the second. Answers false
    /// when the first slot holds nothing.
    private func moveBookmark(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
            let from = args["from"] as? String, !from.isEmpty,
            let to = args["to"] as? String, !to.isEmpty,
            from != to
        else {
            result(
                FlutterError(
                    code: "INVALID_ARGS",
                    message: "moveBookmark requires two distinct slots, 'from' and 'to'",
                    details: nil
                )
            )
            return
        }
        let defaults = UserDefaults.standard
        guard let data = defaults.data(forKey: Self.bookmarkDefaultsKey(for: from)) else {
            result(false)
            return
        }
        defaults.set(data, forKey: Self.bookmarkDefaultsKey(for: to))
        defaults.removeObject(forKey: Self.bookmarkDefaultsKey(for: from))
        if let folder = activeFolders.removeValue(forKey: from) {
            if let previous = activeFolders.updateValue(folder, forKey: to) {
                previous.stopAccessingSecurityScopedResource()
            }
        }
        result(true)
    }

    // MARK: - Coordinated Cloud Folder I/O (iCloud Drive / Google Drive via Files)

    private static func validatedRelativePath(_ raw: String) -> String? {
        if raw.isEmpty || raw.hasPrefix("/") || raw.contains("\\") || raw.contains("\0") {
            return nil
        }
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        if parts.isEmpty { return nil }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
        }
        return raw
    }

    /// Resolves a bookmark safely for the duration of a single background I/O
    /// call. The caller MUST call `stopAccessingSecurityScopedResource()` on
    /// the returned URL when done.
    private static func acquireBookmarkFolder(for key: String) throws -> URL {
        let defaultsKey = Self.bookmarkDefaultsKey(for: key)
        guard let bookmarkData = UserDefaults.standard.data(forKey: defaultsKey) else {
            throw NSError(
                domain: "RewindBoxCloudIO",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "No linked cloud folder for key '\(key)'."]
            )
        }
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        guard url.startAccessingSecurityScopedResource() else {
            throw NSError(
                domain: "RewindBoxCloudIO",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Access to the linked cloud folder was denied."]
            )
        }
        if isStale,
           let refreshed = try? url.bookmarkData(
               options: [],
               includingResourceValuesForKeys: nil,
               relativeTo: nil
           ) {
            UserDefaults.standard.set(refreshed, forKey: defaultsKey)
        }
        return url
    }

    private static func validatedChildURL(in folderURL: URL, relativePath: String) throws -> URL {
        guard let clean = validatedRelativePath(relativePath) else {
            throw NSError(
                domain: "RewindBoxCloudIO",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid relative cloud path."]
            )
        }
        let root = folderURL.standardizedFileURL
        let candidate = root.appendingPathComponent(clean).standardizedFileURL
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(prefix) else {
            throw NSError(
                domain: "RewindBoxCloudIO",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Cloud path escapes the linked folder."]
            )
        }
        return candidate
    }

    private static func iCloudPlaceholderURL(for targetURL: URL) -> URL {
        let parent = targetURL.deletingLastPathComponent()
        let name = targetURL.lastPathComponent
        return parent.appendingPathComponent(".\(name).icloud")
    }

    /// Touches the linked folder through a read-only `NSFileCoordinator` so
    /// File Provider extensions (Google Drive) and evicted iCloud directories
    /// materialize their directory listing before concluding a file is absent.
    private static func refreshCloudDirectoryListingIfNeeded(folder: URL) {
        var coordError: NSError?
        NSFileCoordinator().coordinate(
            readingItemAt: folder,
            options: .withoutChanges,
            error: &coordError
        ) { coordinatedFolder in
            _ = try? FileManager.default.contentsOfDirectory(
                at: coordinatedFolder,
                includingPropertiesForKeys: nil,
                options: []
            )
        }
    }

    /// Starts an iOS background execution assertion on the main thread so a
    /// cloud write or download finishes cleanly if the user backgrounds the app.
    private static func beginCloudBackgroundTask(name: String) -> UIBackgroundTaskIdentifier {
        let app = UIApplication.shared
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = app.beginBackgroundTask(withName: name) {
            if identifier != .invalid {
                app.endBackgroundTask(identifier)
                identifier = .invalid
            }
        }
        return identifier
    }

    private static func endCloudBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }

    private func coordinatedInspectFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let key = args["key"] as? String, !key.isEmpty,
              let relativePath = args["relativePath"] as? String else {
            result(FlutterError(code: "INVALID_ARGS", message: "key and relativePath are required", details: nil))
            return
        }
        Self.cloudIOQueue.async {
            let fm = FileManager.default
            do {
                let folder = try Self.acquireBookmarkFolder(for: key)
                defer { folder.stopAccessingSecurityScopedResource() }
                let target = try Self.validatedChildURL(in: folder, relativePath: relativePath)
                let placeholder = Self.iCloudPlaceholderURL(for: target)
                var existsLocally = fm.fileExists(atPath: target.path)
                var existsPlaceholder = !existsLocally && fm.fileExists(atPath: placeholder.path)
                if !existsLocally && !existsPlaceholder {
                    Self.refreshCloudDirectoryListingIfNeeded(folder: folder)
                    existsLocally = fm.fileExists(atPath: target.path)
                    existsPlaceholder = !existsLocally && fm.fileExists(atPath: placeholder.path)
                }
                guard existsLocally || existsPlaceholder else {
                    DispatchQueue.main.async {
                        result([
                            "exists": false,
                            "isUbiquitous": false,
                            "isDownloaded": false,
                            "sizeBytes": 0,
                            "modifiedMs": 0,
                            "path": target.path,
                        ])
                    }
                    return
                }
                let inspectURL = existsLocally ? target : placeholder
                let values = try? inspectURL.resourceValues(forKeys: [
                    .fileSizeKey,
                    .contentModificationDateKey,
                    .isUbiquitousItemKey,
                    .ubiquitousItemDownloadingStatusKey,
                ])
                let isUbiquitous = (values?.isUbiquitousItem ?? false) || existsPlaceholder
                let status = values?.ubiquitousItemDownloadingStatus
                let isDownloaded: Bool
                if existsPlaceholder {
                    isDownloaded = false
                } else if isUbiquitous {
                    isDownloaded = (status == .current || status == .downloaded || status == nil)
                } else {
                    isDownloaded = true
                }
                let sizeBytes = values?.fileSize ?? 0
                let modifiedMs = Int((values?.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000.0)
                DispatchQueue.main.async {
                    result([
                        "exists": true,
                        "isUbiquitous": isUbiquitous,
                        "isDownloaded": isDownloaded,
                        "sizeBytes": sizeBytes,
                        "modifiedMs": modifiedMs,
                        "path": target.path,
                    ])
                }
            } catch {
                let ns = error as NSError
                DispatchQueue.main.async {
                    result(FlutterError(code: "CLOUD_INSPECT_FAILED", message: ns.localizedDescription, details: nil))
                }
            }
        }
    }

    private func coordinatedReplaceFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let key = args["key"] as? String, !key.isEmpty,
              let relativePath = args["relativePath"] as? String,
              let sourcePath = args["sourcePath"] as? String, !sourcePath.isEmpty else {
            result(FlutterError(code: "INVALID_ARGS", message: "key, relativePath and sourcePath are required", details: nil))
            return
        }
        // `UIApplication.shared` must only be accessed on the main thread.
        let bgTask = Self.beginCloudBackgroundTask(name: "RewindBoxCenter.replaceFile")
        Self.cloudIOQueue.async {
            let fm = FileManager.default
            do {
                let sourceURL = URL(fileURLWithPath: sourcePath)
                guard fm.fileExists(atPath: sourceURL.path) else {
                    throw NSError(
                        domain: "RewindBoxCloudIO",
                        code: 14,
                        userInfo: [NSLocalizedDescriptionKey: "Source backup file does not exist."]
                    )
                }
                let folder = try Self.acquireBookmarkFolder(for: key)
                defer { folder.stopAccessingSecurityScopedResource() }
                let target = try Self.validatedChildURL(in: folder, relativePath: relativePath)
                let parent = target.deletingLastPathComponent()
                if !fm.fileExists(atPath: parent.path) {
                    try fm.createDirectory(at: parent, withIntermediateDirectories: true)
                }
                var coordError: NSError?
                var replaceError: Error?
                NSFileCoordinator().coordinate(
                    writingItemAt: target,
                    options: .forReplacing,
                    error: &coordError
                ) { coordinatedURL in
                    do {
                        let replacementDir: URL?
                        do {
                            replacementDir = try fm.url(
                                for: .itemReplacementDirectory,
                                in: .userDomainMask,
                                appropriateFor: coordinatedURL,
                                create: true
                            )
                        } catch {
                            replacementDir = nil
                        }
                        guard let replacementDir else {
                            // Some third-party File Providers refuse `.itemReplacementDirectory`.
                            if fm.fileExists(atPath: coordinatedURL.path) {
                                try fm.removeItem(at: coordinatedURL)
                            }
                            try fm.copyItem(at: sourceURL, to: coordinatedURL)
                            return
                        }
                        defer { try? fm.removeItem(at: replacementDir) }
                        let stagedURL = replacementDir.appendingPathComponent(coordinatedURL.lastPathComponent)
                        try fm.copyItem(at: sourceURL, to: stagedURL)
                        if fm.fileExists(atPath: coordinatedURL.path) {
                            do {
                                _ = try fm.replaceItemAt(
                                    coordinatedURL,
                                    withItemAt: stagedURL,
                                    backupItemName: nil,
                                    options: []
                                )
                            } catch {
                                try fm.removeItem(at: coordinatedURL)
                                if fm.fileExists(atPath: stagedURL.path) {
                                    try fm.moveItem(at: stagedURL, to: coordinatedURL)
                                } else {
                                    try fm.copyItem(at: sourceURL, to: coordinatedURL)
                                }
                            }
                        } else {
                            do {
                                try fm.moveItem(at: stagedURL, to: coordinatedURL)
                            } catch {
                                let nsError = error as NSError
                                if nsError.code == NSFileWriteFileExistsError ||
                                    fm.fileExists(atPath: coordinatedURL.path) {
                                    try? fm.removeItem(at: coordinatedURL)
                                }
                                try fm.copyItem(at: sourceURL, to: coordinatedURL)
                            }
                        }
                    } catch {
                        replaceError = error
                    }
                }
                if let err = coordError { throw err }
                if let err = replaceError { throw err }
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(true)
                }
            } catch {
                let ns = error as NSError
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(FlutterError(code: "CLOUD_WRITE_FAILED", message: ns.localizedDescription, details: nil))
                }
            }
        }
    }

    private func coordinatedCopyOutFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let key = args["key"] as? String, !key.isEmpty,
              let relativePath = args["relativePath"] as? String,
              let destinationPath = args["destinationPath"] as? String, !destinationPath.isEmpty else {
            result(FlutterError(code: "INVALID_ARGS", message: "key, relativePath and destinationPath are required", details: nil))
            return
        }
        // `UIApplication.shared` must only be accessed on the main thread.
        let bgTask = Self.beginCloudBackgroundTask(name: "RewindBoxCenter.copyOutFile")
        Self.cloudIOQueue.async {
            let fm = FileManager.default
            do {
                let folder = try Self.acquireBookmarkFolder(for: key)
                defer { folder.stopAccessingSecurityScopedResource() }
                let target = try Self.validatedChildURL(in: folder, relativePath: relativePath)
                let placeholder = Self.iCloudPlaceholderURL(for: target)
                if !fm.fileExists(atPath: target.path) && !fm.fileExists(atPath: placeholder.path) {
                    Self.refreshCloudDirectoryListingIfNeeded(folder: folder)
                }
                let values = try? target.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                if fm.fileExists(atPath: placeholder.path) ||
                    (values?.isUbiquitousItem == true && values?.ubiquitousItemDownloadingStatus == .notDownloaded) {
                    try? fm.startDownloadingUbiquitousItem(at: target)
                }
                let destURL = URL(fileURLWithPath: destinationPath)
                let destParent = destURL.deletingLastPathComponent()
                if !fm.fileExists(atPath: destParent.path) {
                    try fm.createDirectory(at: destParent, withIntermediateDirectories: true)
                }
                var coordError: NSError?
                var copyError: Error?
                NSFileCoordinator().coordinate(
                    readingItemAt: target,
                    options: [],
                    error: &coordError
                ) { coordinatedURL in
                    do {
                        if fm.fileExists(atPath: destURL.path) {
                            try fm.removeItem(at: destURL)
                        }
                        try fm.copyItem(at: coordinatedURL, to: destURL)
                    } catch {
                        copyError = error
                    }
                }
                if let err = coordError { throw err }
                if let err = copyError { throw err }
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(destURL.path)
                }
            } catch {
                let ns = error as NSError
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(FlutterError(code: "CLOUD_READ_FAILED", message: ns.localizedDescription, details: nil))
                }
            }
        }
    }

    private func coordinatedDeleteFile(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
              let key = args["key"] as? String, !key.isEmpty,
              let relativePath = args["relativePath"] as? String else {
            result(FlutterError(code: "INVALID_ARGS", message: "key and relativePath are required", details: nil))
            return
        }
        // `UIApplication.shared` must only be accessed on the main thread.
        let bgTask = Self.beginCloudBackgroundTask(name: "RewindBoxCenter.deleteFile")
        Self.cloudIOQueue.async {
            let fm = FileManager.default
            do {
                let folder = try Self.acquireBookmarkFolder(for: key)
                defer { folder.stopAccessingSecurityScopedResource() }
                let target = try Self.validatedChildURL(in: folder, relativePath: relativePath)
                let placeholder = Self.iCloudPlaceholderURL(for: target)
                let existsLocal = fm.fileExists(atPath: target.path)
                let existsPlaceholder = !existsLocal && fm.fileExists(atPath: placeholder.path)
                guard existsLocal || existsPlaceholder else {
                    DispatchQueue.main.async {
                        Self.endCloudBackgroundTask(bgTask)
                        result(false)
                    }
                    return
                }
                let deleteURL = existsLocal ? target : placeholder
                var coordError: NSError?
                var deleteError: Error?
                NSFileCoordinator().coordinate(
                    writingItemAt: deleteURL,
                    options: .forDeleting,
                    error: &coordError
                ) { coordinatedURL in
                    do {
                        if fm.fileExists(atPath: coordinatedURL.path) {
                            try fm.removeItem(at: coordinatedURL)
                        }
                    } catch {
                        deleteError = error
                    }
                }
                if let err = coordError { throw err }
                if let err = deleteError { throw err }
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(true)
                }
            } catch {
                let ns = error as NSError
                DispatchQueue.main.async {
                    Self.endCloudBackgroundTask(bgTask)
                    result(FlutterError(code: "CLOUD_DELETE_FAILED", message: ns.localizedDescription, details: nil))
                }
            }
        }
    }

    /// Reacquire only a matching security scope for the entire coordinated
    /// deletion. A stale/denied bookmark is an error, never a missing ROM.
    private func deleteGameFile(path: String, result: @escaping FlutterResult) {
        DispatchQueue.global(qos: .userInitiated).async {
            let files = FileManager.default
            let requested = URL(fileURLWithPath: path).standardizedFileURL
            let target = requested.resolvingSymlinksInPath()
            let home = URL(fileURLWithPath: NSHomeDirectory()).resolvingSymlinksInPath()
            var grant: URL?
            defer { grant?.stopAccessingSecurityScopedResource() }
            func inside(_ child: URL, _ root: URL) -> Bool {
                child.path.hasPrefix(root.path + "/")
            }
            do {
                if !inside(target, home) {
                    for (key, value) in UserDefaults.standard.dictionaryRepresentation()
                        where key == Self.legacyBookmarkDefaultsKey || key.hasPrefix(Self.legacyBookmarkDefaultsKey + ".") {
                        guard let data = value as? Data else { continue }
                        var stale = false
                        guard let root = try? URL(resolvingBookmarkData: data, options: [.withoutUI],
                                                  relativeTo: nil, bookmarkDataIsStale: &stale),
                              inside(requested, root.standardizedFileURL),
                              root.startAccessingSecurityScopedResource() else { continue }
                        if inside(target, root.resolvingSymlinksInPath()) {
                            grant = root
                            if stale, let refreshed = try? root.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                                UserDefaults.standard.set(refreshed, forKey: key)
                            }
                            break
                        }
                        root.stopAccessingSecurityScopedResource()
                    }
                    guard grant != nil else {
                        throw NSError(domain: "NeoStationGameDelete", code: 1, userInfo: [NSLocalizedDescriptionKey:
                            "The game's folder is no longer accessible. Relink its folder in RewindBox before deleting it."])
                    }
                }
                // Refuse a library root/directory. Installed PS3 folders are
                // removed only by the separately validated private-root plan.
                let attributes: [FileAttributeKey: Any]
                do { attributes = try files.attributesOfItem(atPath: target.path) }
                catch let error as NSError where error.domain == NSCocoaErrorDomain &&
                    (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
                    _ = try files.contentsOfDirectory(atPath: target.deletingLastPathComponent().path)
                    DispatchQueue.main.async { result(nil) }
                    return
                }
                guard attributes[.type] as? FileAttributeType != .typeDirectory else {
                    throw NSError(domain: "NeoStationGameDelete", code: 2, userInfo: [NSLocalizedDescriptionKey:
                        "Refusing to remove a ROM folder through file deletion."])
                }
                var coordinationError: NSError?
                var removalError: Error?
                NSFileCoordinator().coordinate(writingItemAt: target, options: .forDeleting, error: &coordinationError) { url in
                    do { try files.removeItem(at: url) } catch { removalError = error }
                }
                if let error = coordinationError { throw error }
                if let error = removalError { throw error }
                DispatchQueue.main.async { result(nil) }
            } catch {
                let native = error as NSError
                DispatchQueue.main.async {
                    result(FlutterError(code: "GAME_DELETE_FAILED", message: native.localizedDescription,
                                        details: ["domain": native.domain, "code": native.code]))
                }
            }
        }
    }

    // MARK: - iOS audio session

    /// Registers infrequent structural recovery hooks. Normal player
    /// starts, pauses, volume changes and disposals never touch
    /// AVAudioSession.
    private func installAudioSessionObservers() {
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        audioSessionObservers.append(
            center.addObserver(forName: Notification.Name("RewindBox.MeloNX.AudioOwnership"),
                               object: nil, queue: .main) { [weak self] event in
                self?.melonxOwnsAudioSession = event.userInfo?["active"] as? Bool ?? false
            }
        )

        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: .main
            ) { [weak self] notification in
                guard let self else { return }
                guard
                    let number = notification.userInfo?[
                        AVAudioSessionInterruptionTypeKey
                    ] as? NSNumber,
                    let type = AVAudioSession.InterruptionType(
                        rawValue: number.uintValue
                    )
                else {
                    return
                }

                switch type {
                case .began:
                    self.audioSessionKnownActive = false
                case .ended:
                    try? self.applySilentModeAudioSession(
                        forceActivation: true
                    )
                @unknown default:
                    break
                }
            }
        )

        audioSessionObservers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: session,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                try? self.applySilentModeAudioSession(
                    forceActivation: false
                )
            }
        )
    }

    deinit {
        for observer in audioSessionObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Applies NeoStation's one app-wide audio policy.
    ///
    /// Category writes are skipped when the session is already correct.
    /// Activation is forced only at startup, application resume, shared
    /// SoLoud engine creation, game-session return, or interruption end.
    @discardableResult
    private func applySilentModeAudioSession(
        forceActivation: Bool
    ) throws -> Bool {
        // A category change itself emits a route notification. Do not reset
        // the game's playback session to ambient while MeloNX owns it.
        guard !melonxOwnsAudioSession else { return true }
        let session = AVAudioSession.sharedInstance()
        let desiredOptions: AVAudioSession.CategoryOptions = [
            .mixWithOthers
        ]
        let categoryNeedsUpdate =
            session.category != .ambient ||
            session.mode != .default ||
            session.categoryOptions != desiredOptions

        if categoryNeedsUpdate {
            try session.setCategory(
                .ambient,
                mode: .default,
                options: desiredOptions
            )
        }

        if forceActivation || !audioSessionKnownActive {
            try session.setActive(true)
            audioSessionKnownActive = true
        }
        return true
    }

    private func configureAudioSessionForSilentMode(
        result: @escaping FlutterResult
    ) {
        if melonxOwnsAudioSession {
            result(true)
            return
        }
        ExternalFolderAccessPlugin.audioSessionQueue.async { [weak self] in
            do {
                let session = AVAudioSession.sharedInstance()
                let desiredOptions: AVAudioSession.CategoryOptions = [
                    .mixWithOthers
                ]
                let categoryNeedsUpdate =
                    session.category != .ambient ||
                    session.mode != .default ||
                    session.categoryOptions != desiredOptions

                if categoryNeedsUpdate {
                    try session.setCategory(
                        .ambient,
                        mode: .default,
                        options: desiredOptions
                    )
                }

                try session.setActive(true)
                DispatchQueue.main.async {
                    if let strongSelf = self, !strongSelf.melonxOwnsAudioSession {
                        strongSelf.audioSessionKnownActive = true
                    }
                    result(true)
                }
            } catch {
                DispatchQueue.main.async {
                    result(
                        FlutterError(
                            code: "AUDIO_SESSION_FAILED",
                            message: error.localizedDescription,
                            details: nil
                        )
                    )
                }
            }
        }
    }

    // MARK: - Raw URL opening

    /// Opens a custom URL exactly as supplied by Dart. Unlike constructing a
    /// Dart Uri first, this preserves the original case of the authority/host
    /// text. MeloNX currently dispatches `gameInfo` case-sensitively.
    private func openRawUrl(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
            let raw = args["url"] as? String,
            !raw.isEmpty,
            let url = URL(string: raw)
        else {
            result(
                FlutterError(
                    code: "INVALID_URL",
                    message: "openRawUrl requires a valid 'url' string argument",
                    details: nil
                )
            )
            return
        }

        UIApplication.shared.open(url, options: [:]) { opened in
            result(opened)
        }
    }

    // MARK: - Immediate StikDebug request

    private func openJitRequest(
        call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        guard let args = call.arguments as? [String: Any],
            let targetBaseBundleId = args["targetBaseBundleId"] as? String,
            !targetBaseBundleId.isEmpty
        else {
            result(FlutterError(
                code: "INVALID_ARGS",
                message: "openJitRequest requires targetBaseBundleId",
                details: nil
            ))
            return
        }

        let scriptName = ((args["scriptName"] as? String) ?? "universal.js")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let debugFileName = Self.safeDebugFileName(
            (args["debugFileName"] as? String) ?? "jit_request_debug.txt"
        )
        let suffix = Self.currentSideloadBundleSuffix()
        let targetBundleId = (suffix?.isEmpty == false)
            ? "\(targetBaseBundleId).\(suffix!)"
            : targetBaseBundleId

        var components = URLComponents()
        components.scheme = "stikjit"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: targetBundleId),
            URLQueryItem(name: "script-name", value: scriptName),
        ]
        if let scriptData = args["scriptData"] as? String,
            !scriptData.isEmpty
        {
            components.queryItems?.append(
                URLQueryItem(name: "script-data", value: scriptData)
            )
        }

        guard let url = components.url else {
            result(FlutterError(
                code: "INVALID_JIT_URL",
                message: "Could not build StikDebug request URL",
                details: nil
            ))
            return
        }

        Self.writeLaunchDebug(
            fileName: debugFileName,
            replace: true,
            message: "STATE: JIT_REQUEST\n"
                + "Application state: \(Self.applicationStateName())\n"
                + "Target base bundle: \(targetBaseBundleId)\n"
                + "Target effective bundle: \(targetBundleId)\n"
                + "Script: \(scriptName)\n"
                + "URL: \(url.absoluteString)"
        )

        UIApplication.shared.open(url, options: [:]) { opened in
            Self.writeLaunchDebug(
                fileName: debugFileName,
                replace: false,
                message: opened ? "STATE: JIT_REQUEST_OPENED" : "STATE: JIT_REQUEST_FAILED"
            )
            result(opened)
        }
    }

    /// Returns the suffix SideStore/AltStore appended to NeoStation's original
    /// bundle identifier, if any. Example:
    ///   com.neogamelab.neostation.ABC123
    /// becomes:
    ///   ABC123
    /// The same suffix can then be applied to the official emulator bundle ID.
    private static func currentSideloadBundleSuffix() -> String? {
        let baseBundleId = "com.neogamelab.neostation"
        guard let currentBundleId = Bundle.main.bundleIdentifier,
            !currentBundleId.isEmpty,
            currentBundleId != baseBundleId
        else {
            return nil
        }

        let prefix = "\(baseBundleId)."
        guard currentBundleId.hasPrefix(prefix) else {
            return nil
        }

        let suffix = String(currentBundleId.dropFirst(prefix.count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return suffix.isEmpty ? nil : suffix
    }

    private static func safeDebugFileName(_ value: String) -> String {
        let candidate = URL(fileURLWithPath: value).lastPathComponent
        return candidate.isEmpty ? "jit_launch_debug.txt" : candidate
    }

    private static func launchDiagnosticComponents(_ name: String) -> [String] {
        let lower = name.lowercased()
        if lower.hasPrefix("rpcs3") { return ["PS3"] }
        if lower.hasPrefix("armsx2") { return ["PS2"] }
        if lower.hasPrefix("melonx") || lower.hasPrefix("ryujinx") { return ["Switch"] }
        if lower.hasPrefix("dolphin") { return ["Dolphin"] }
        if lower.hasPrefix("libretro") || lower.hasPrefix("retroarch") { return ["System", "Libretro"] }
        return ["System", "JIT"]
    }

    private static func writeLaunchDebug(
        fileName: String,
        replace: Bool,
        message: String
    ) {
        guard let documents = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first else { return }

        let safeName = safeDebugFileName(fileName)
        let diagnostics = launchDiagnosticComponents(safeName).reduce(
            documents.appendingPathComponent("Diagnostics",isDirectory:true)
        ) { $0.appendingPathComponent($1,isDirectory:true) }
        try? FileManager.default.createDirectory(
            at: diagnostics,
            withIntermediateDirectories: true
        )
        let fileURL = diagnostics.appendingPathComponent(safeName)
        let line = "--- \(ISO8601DateFormatter().string(from: Date())) ---\n\(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        do {
            if replace || !FileManager.default.fileExists(atPath: fileURL.path) {
                try data.write(to: fileURL, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            }
        } catch {
            // Diagnostics must never interfere with launching a game.
        }
    }

    // MARK: - Open In

    /// Presents iOS's genuine "Open In" menu for a file — a different API
    /// from the general Share Sheet (UIActivityViewController, used
    /// elsewhere via the share_plus package). "Open In" specifically hands
    /// the file to an app that declared itself able to *own*/import that
    /// document type, which is the traditional "here's a file, please open
    /// it" flow — distinct from "here's some content, do something with
    /// it" (sharing). Whether RetroArch actually treats these two
    /// differently (e.g. jumping straight into a game it already
    /// recognizes vs. re-importing) is exactly what this exists to test.
    private func openInMenu(call: FlutterMethodCall, result: @escaping FlutterResult) {
        guard let args = call.arguments as? [String: Any],
            let filePath = args["path"] as? String
        else {
            result(
                FlutterError(
                    code: "INVALID_ARGS",
                    message: "openInMenu requires a 'path' string argument",
                    details: nil
                )
            )
            return
        }

        guard let rootVC = Self.topViewController(), let view = rootVC.view else {
            result(
                FlutterError(
                    code: "NO_ROOT_VC",
                    message: "No root view controller available to present the menu from",
                    details: nil
                )
            )
            return
        }

        let fileURL = URL(fileURLWithPath: filePath)
        guard FileManager.default.fileExists(atPath: filePath) else {
            result(
                FlutterError(
                    code: "FILE_NOT_FOUND",
                    message: "No file at \(filePath)",
                    details: nil
                )
            )
            return
        }

        let controller = UIDocumentInteractionController(url: fileURL)
        controller.delegate = self
        documentInteractionController = controller

        // Centered rect as a reasonable default anchor for the iPad
        // popover; exact position doesn't affect whether an app can open
        // the file, only where the menu visually appears from.
        let anchorRect = CGRect(
            x: view.bounds.midX - 1,
            y: view.bounds.midY - 1,
            width: 2,
            height: 2
        )

        let didPresent = controller.presentOpenInMenu(
            from: anchorRect,
            in: view,
            animated: true
        )
        result(didPresent)
    }

    // MARK: - Helpers

    /// The window a picker or a menu is shown from: the key window of the
    /// scene the user is looking at, else a visible window of that scene;
    /// another scene only when none is active.
    private static func presentingWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        let windows = (active.isEmpty ? scenes : active).flatMap { $0.windows }
        let usable = windows.filter { !$0.isHidden && $0.rootViewController != nil }
        if let key = usable.first(where: { $0.isKeyWindow }) { return key }
        if let normal = usable.first(where: { $0.windowLevel == .normal }) { return normal }
        return usable.first
    }

    /// Whether a document picker is shown right now (not one on its way out).
    private static func documentPickerIsOnScreen() -> Bool {
        var controller = presentingWindow()?.rootViewController
        while let presented = controller?.presentedViewController {
            if presented is UIDocumentPickerViewController && !presented.isBeingDismissed {
                return true
            }
            controller = presented
        }
        return false
    }

    private static func topViewController() -> UIViewController? {
        var top = presentingWindow()?.rootViewController
        // A controller that is being dismissed cannot present: stop below it.
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        return top
    }
}
