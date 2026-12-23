import Foundation
import SwiftUI
import Translation
import UIKit

public enum RBTranslationEngineError: Error, LocalizedError, Sendable, Equatable {
    case unsupportedLanguagePair
    case modelNotInstalled(source: String, target: String)
    case hostUnavailable
    case sessionCancelled
    case mismatchedResponse
    case translationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedLanguagePair:
            return "Language pair is not supported by iOS Translation."
        case let .modelNotInstalled(source, target):
            return "Offline translation model required (\(source.uppercased()) → \(target.uppercased()))."
        case .hostUnavailable:
            return "On-device Apple Translation host is temporarily unavailable."
        case .sessionCancelled:
            return "Translation request was cancelled."
        case .mismatchedResponse:
            return "Translation response identifiers did not match the request."
        case let .translationFailed(message):
            return message
        }
    }
}

/// Abstract translation provider so real Apple Translation and deterministic XCTest doubles share one contract.
public protocol RBTextTranslating: Sendable {
    func translateBatch(
        _ items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String]

    func checkAvailability(
        sourceLanguage: String?,
        targetLanguage: String
    ) async -> RBTranslationAvailabilityState

    func prepareLanguagePair(
        sourceLanguage: String,
        targetLanguage: String
    ) async throws

    func supportedLanguageCodes() async -> [String]

    /// Returns source language codes whose offline Apple Translation model is already `.installed`
    /// for translating into `targetLanguage` (never triggers system download prompts).
    func installedSourceLanguages(forTarget targetLanguage: String) async -> Set<String>
}

public extension RBTextTranslating {
    func installedSourceLanguages(forTarget targetLanguage: String) async -> Set<String> {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        let candidates = ["en", "ja", "zh-Hans", "zh-Hant", "ko", "fr", "de", "es", "it", "pt", "ru", "ar"]
        var installed = Set<String>()
        for code in candidates where code != targetNorm {
            let status = await checkAvailability(sourceLanguage: code, targetLanguage: targetNorm)
            if status == .installed {
                installed.insert(code)
            }
        }
        return installed
    }
}

/// Non-key overlay window hosting the invisible SwiftUI `.translationTask` bridge.
///
/// Touch safety invariants:
/// - During live gameplay translation (`.installed` pairs only), `allowsInteractivePresentation` is
///   STRICTLY `false` and `isUserInteractionEnabled` is `false`: this window NEVER intercepts any
///   touch, NEVER becomes key, and NEVER freezes the game or in-game menu.
/// - `allowsInteractivePresentation` is turned on ONLY while the user explicitly taps
///   "Télécharger / Préparer le modèle" inside the settings menu, and is unconditionally reset
///   to `false` in `defer` when preparation finishes or is cancelled.
@MainActor
private final class RBTranslationHostWindow: UIWindow {
    var allowsInteractivePresentation: Bool = false {
        didSet {
            isUserInteractionEnabled = allowsInteractivePresentation
            windowLevel = allowsInteractivePresentation ? (.alert + 1) : (.normal - 1)
        }
    }

    override var canBecomeKey: Bool {
        allowsInteractivePresentation && rootViewController?.presentedViewController != nil
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard allowsInteractivePresentation,
              rootViewController?.presentedViewController != nil
        else {
            return nil
        }
        return super.hitTest(point, with: event)
    }
}

/// Thread-safe one-shot wrapper around a `CheckedContinuation` guaranteeing at-most-once resumption
/// across concurrent `.translationTask` replies, timeouts, and cancellation.
final class RBTranslationOnceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var onComplete: (@Sendable () -> Void)?

    init(_ continuation: CheckedContinuation<T, any Error>, onComplete: (@Sendable () -> Void)? = nil) {
        self.continuation = continuation
        self.onComplete = onComplete
    }

    func setOnComplete(_ handler: @escaping @Sendable () -> Void) {
        let alreadyDone = lock.withLock { () -> Bool in
            if continuation == nil { return true }
            onComplete = handler
            return false
        }
        if alreadyDone {
            handler()
        }
    }

    func resume(returning value: T) {
        resume(with: .success(value))
    }

    func resume(throwing error: any Error) {
        resume(with: .failure(error))
    }

    func resume(with result: Result<T, any Error>) {
        let pending: (CheckedContinuation<T, any Error>, (@Sendable () -> Void)?)? = lock.withLock {
            guard let c = continuation else { return nil }
            let cb = onComplete
            continuation = nil
            onComplete = nil
            return (c, cb)
        }
        guard let pending else { return }
        pending.1?()
        pending.0.resume(with: result)
    }
}

/// On-device translation engine powered exclusively by Apple's `Translation` framework:
/// - `TranslationSession`, `TranslationSession.Request`, `TranslationSession.Response`
/// - `translations(from:)`, `prepareTranslation()`, `LanguageAvailability`, `.translationTask()`
///
/// Gameplay safety invariants:
/// - Live gameplay `translateBatch(...)` ONLY runs when `LanguageAvailability.status(from:to:) == .installed`.
///   It NEVER invokes `.translationTask` on `.supported` (uninstalled) or `nil` (unspecified) source
///   languages, making unexpected mid-game Apple "Téléchargements requis" popups impossible.
/// - Explicit user-triggered `prepareLanguagePair(...)` (from the settings menu) is the ONLY path
///   that intentionally triggers Apple's on-device language pack download UI.
/// - On any timeout or session failure, the warm `.translationTask` stream is reset cleanly so
///   subsequent gameplay frames never stall behind a wedged task.
@MainActor
public final class RBTranslationAppleEngine: ObservableObject, RBTextTranslating {
    public static let shared = RBTranslationAppleEngine()

    public struct ActiveSessionDescriptor: Equatable, Sendable {
        public let sessionID: UUID
        public let sourceLanguage: String?
        public let targetLanguage: String
    }

    enum WorkCommand: Sendable {
        case translate(
            id: UUID,
            items: [(id: String, text: String)],
            reply: RBTranslationOnceBox<[String: String]>
        )
        case prepare(
            id: UUID,
            reply: RBTranslationOnceBox<Void>
        )
    }

    @Published public private(set) var activeSession: ActiveSessionDescriptor?

    private var hostWindow: RBTranslationHostWindow?
    private var streamContinuation: AsyncStream<WorkCommand>.Continuation?
    private var activeStream: AsyncStream<WorkCommand>?
    private var inFlightTasks: [String: Task<[String: String], any Error>] = [:]
    private var confirmedInstalledPairs: Set<String> = []
    private let batchTimeout: Duration
    private let prepareTimeout: Duration

    public init(
        batchTimeout: Duration = .seconds(6),
        prepareTimeout: Duration = .seconds(180)
    ) {
        self.batchTimeout = batchTimeout
        self.prepareTimeout = prepareTimeout
    }

    /// Pure testable helper validating `TranslationSession.Response` `clientIdentifier` alignment.
    public nonisolated static func mapResponses(
        _ responses: [(clientIdentifier: String?, targetText: String)],
        expectedIDs: [String]
    ) throws -> [String: String] {
        let expectedSet = Set(expectedIDs)
        var mapped: [String: String] = [:]
        mapped.reserveCapacity(expectedIDs.count)

        for (identifier, text) in responses {
            guard let identifier, expectedSet.contains(identifier), mapped[identifier] == nil else {
                throw RBTranslationEngineError.mismatchedResponse
            }
            mapped[identifier] = text
        }
        guard mapped.count == expectedSet.count else {
            throw RBTranslationEngineError.mismatchedResponse
        }
        return mapped
    }

    public nonisolated func supportedLanguageCodes() async -> [String] {
        let availability = LanguageAvailability()
        let appleLanguages = await availability.supportedLanguages
        var codes: [String] = []
        var seen = Set<String>()
        for lang in appleLanguages {
            let normalized = RBTranslationSettings.normalizeLanguageCode(
                lang.minimalIdentifier,
                allowAuto: false
            )
            if !seen.contains(normalized) {
                seen.insert(normalized)
                codes.append(normalized)
            }
        }
        if codes.isEmpty {
            return RBTranslationLocale.preferredLanguageCodes
        }
        let preferredOrder = Dictionary(
            uniqueKeysWithValues: RBTranslationLocale.preferredLanguageCodes.enumerated().map { ($1, $0) }
        )
        return codes.sorted { a, b in
            let ia = preferredOrder[a] ?? Int.max
            let ib = preferredOrder[b] ?? Int.max
            if ia != ib { return ia < ib }
            return a < b
        }
    }

    public nonisolated func checkAvailability(
        sourceLanguage: String?,
        targetLanguage: String
    ) async -> RBTranslationAvailabilityState {
        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        guard let sourceLanguage,
              sourceLanguage.lowercased() != "auto"
        else {
            return .unknown
        }
        let sourceNorm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: false)
        if sourceNorm == targetNorm {
            return .installed
        }
        let availability = LanguageAvailability()
        let status = await availability.status(
            from: Locale.Language(identifier: sourceNorm),
            to: Locale.Language(identifier: targetNorm)
        )
        switch status {
        case .installed: return .installed
        case .supported: return .supported
        case .unsupported: return .unsupported
        @unknown default: return .unknown
        }
    }

    public func prepareLanguagePair(sourceLanguage: String, targetLanguage: String) async throws {
        let src = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: false)
        let dst = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        if src == dst { return }

        let status = await checkAvailability(sourceLanguage: src, targetLanguage: dst)
        guard status != .unsupported else {
            throw RBTranslationEngineError.unsupportedLanguagePair
        }
        if status == .installed {
            return
        }

        ensureHostAttached()
        guard let window = hostWindow else {
            throw RBTranslationEngineError.hostUnavailable
        }
        // Only enable interactive modal presentation during explicit user-triggered model download.
        window.allowsInteractivePresentation = true
        defer {
            if let presented = window.rootViewController?.presentedViewController {
                presented.dismiss(animated: false)
            }
            window.allowsInteractivePresentation = false
        }

        // Always start a fresh `.translationTask` for explicit model preparation so iOS reliably
        // presents the system language-pack download sheet.
        resetWarmSession()
        ensureWarmSession(sourceLanguage: src, targetLanguage: dst)
        guard let continuation = streamContinuation else {
            throw RBTranslationEngineError.hostUnavailable
        }

        let timeoutDuration = prepareTimeout
        do {
            try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, any Error>) in
                let box = RBTranslationOnceBox<Void>(reply)
                let timeoutTask = Task {
                    do { try await Task.sleep(for: timeoutDuration) } catch { return }
                    box.resume(throwing: RBTranslationEngineError.hostUnavailable)
                }
                box.setOnComplete { timeoutTask.cancel() }
                continuation.yield(.prepare(id: UUID(), reply: box))
            }
        } catch {
            resetWarmSession()
            throw error
        }
    }

    public func translateBatch(
        _ items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        try Task.checkCancellation()
        guard !items.isEmpty else { return [:] }

        let targetNorm = RBTranslationSettings.normalizeLanguageCode(targetLanguage, allowAuto: false)
        let sourceNorm: String? = {
            guard let sourceLanguage else { return nil }
            let norm = RBTranslationSettings.normalizeLanguageCode(sourceLanguage, allowAuto: true)
            return norm == "auto" ? nil : norm
        }()

        // Short-circuit when source and target match.
        if let sourceNorm, sourceNorm == targetNorm {
            return Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.text) })
        }

        // Deduplicate identical concurrent in-flight batches.
        let batchKey = "\(sourceNorm ?? "auto")|\(targetNorm)|" + items.map { "\($0.id):\($0.text)" }.joined(separator: "\u{1E}")
        if let existingTask = inFlightTasks[batchKey] {
            return try await existingTask.value
        }

        let task = Task<[String: String], any Error> { @MainActor [weak self] in
            guard let self else { throw RBTranslationEngineError.sessionCancelled }
            return try await self.executeBatch(
                items: items,
                sourceLanguage: sourceNorm,
                targetLanguage: targetNorm
            )
        }
        inFlightTasks[batchKey] = task
        defer { inFlightTasks.removeValue(forKey: batchKey) }
        return try await task.value
    }

    /// Tears down the warm `.translationTask` session and releases the invisible host window when idle.
    public func teardownIfIdle() {
        resetWarmSession()
        if let presented = hostWindow?.rootViewController?.presentedViewController {
            presented.dismiss(animated: false)
        }
        hostWindow?.allowsInteractivePresentation = false
        hostWindow?.isHidden = true
        hostWindow?.rootViewController = nil
        hostWindow = nil
    }

    func commandStream(for sessionID: UUID) -> AsyncStream<WorkCommand>? {
        guard activeSession?.sessionID == sessionID else { return nil }
        return activeStream
    }

    private func resetWarmSession() {
        streamContinuation?.finish()
        streamContinuation = nil
        activeStream = nil
        activeSession = nil
        confirmedInstalledPairs.removeAll()
    }

    private func executeBatch(
        items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        // Strict anti-popup gameplay invariant:
        // NEVER invoke `.translationTask` with `source == nil` or an uninstalled `.supported` pair
        // during live gameplay, because Apple's `Translation` framework would pop up a fullscreen
        // "Téléchargements requis" modal over the running game and interrupt/block user input.
        guard let concreteSource = sourceLanguage, !concreteSource.isEmpty else {
            throw RBTranslationEngineError.unsupportedLanguagePair
        }

        let pairKey = "\(concreteSource)->\(targetLanguage)"
        if !confirmedInstalledPairs.contains(pairKey) {
            let availability = await checkAvailability(
                sourceLanguage: concreteSource,
                targetLanguage: targetLanguage
            )
            switch availability {
            case .installed:
                confirmedInstalledPairs.insert(pairKey)
            case .supported:
                throw RBTranslationEngineError.modelNotInstalled(source: concreteSource, target: targetLanguage)
            case .unsupported, .unknown:
                throw RBTranslationEngineError.unsupportedLanguagePair
            }
        }

        ensureHostAttached()
        guard let window = hostWindow else {
            throw RBTranslationEngineError.hostUnavailable
        }
        window.allowsInteractivePresentation = false

        ensureWarmSession(sourceLanguage: concreteSource, targetLanguage: targetLanguage)
        guard let continuation = streamContinuation else {
            throw RBTranslationEngineError.hostUnavailable
        }

        let timeoutDuration = batchTimeout
        do {
            return try await withCheckedThrowingContinuation { (reply: CheckedContinuation<[String: String], any Error>) in
                let box = RBTranslationOnceBox<[String: String]>(reply)
                let timeoutTask = Task {
                    do { try await Task.sleep(for: timeoutDuration) } catch { return }
                    box.resume(throwing: RBTranslationEngineError.hostUnavailable)
                }
                box.setOnComplete { timeoutTask.cancel() }
                continuation.yield(.translate(id: UUID(), items: items, reply: box))
            }
        } catch {
            // Reset the warm `.translationTask` immediately so a cancelled/timed-out stream
            // never wedges subsequent frames.
            resetWarmSession()
            throw error
        }
    }

    private func ensureHostAttached() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: {
                $0.session.role == .windowApplication
                    && ($0.activationState == .foregroundActive || $0.activationState == .foregroundInactive)
            })
        else {
            return
        }

        if hostWindow?.windowScene === scene {
            return
        }

        hostWindow?.allowsInteractivePresentation = false
        hostWindow?.isHidden = true
        hostWindow?.rootViewController = nil
        hostWindow = nil

        let host = UIHostingController(rootView: RBTranslationSwiftUIHost(engine: self))
        host.view.backgroundColor = .clear
        let window = RBTranslationHostWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.allowsInteractivePresentation = false
        window.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        hostWindow = window
    }

    private func ensureWarmSession(sourceLanguage: String?, targetLanguage: String) {
        if let existing = activeSession,
           existing.sourceLanguage == sourceLanguage,
           existing.targetLanguage == targetLanguage,
           streamContinuation != nil
        {
            return
        }

        streamContinuation?.finish()
        let (stream, continuation) = AsyncStream<WorkCommand>.makeStream(
            bufferingPolicy: .bufferingNewest(2)
        )
        activeStream = stream
        streamContinuation = continuation
        activeSession = ActiveSessionDescriptor(
            sessionID: UUID(),
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage
        )
    }
}

@MainActor
private struct RBTranslationSwiftUIHost: View {
    @ObservedObject var engine: RBTranslationAppleEngine

    var body: some View {
        Group {
            if let descriptor = engine.activeSession {
                RBTranslationTaskSessionView(descriptor: descriptor, engine: engine)
                    .id(descriptor.sessionID)
            } else {
                Color.clear
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

@MainActor
private struct RBTranslationTaskSessionView: View {
    let descriptor: RBTranslationAppleEngine.ActiveSessionDescriptor
    let engine: RBTranslationAppleEngine

    private var configuration: TranslationSession.Configuration {
        TranslationSession.Configuration(
            source: descriptor.sourceLanguage.map { Locale.Language(identifier: $0) },
            target: Locale.Language(identifier: descriptor.targetLanguage)
        )
    }

    var body: some View {
        Color.clear.translationTask(configuration) { @Sendable [descriptor, engine] session in
            guard let stream = await engine.commandStream(for: descriptor.sessionID) else {
                return
            }

            for await command in stream {
                if Task.isCancelled {
                    switch command {
                    case let .translate(_, _, reply):
                        reply.resume(throwing: RBTranslationEngineError.sessionCancelled)
                    case let .prepare(_, reply):
                        reply.resume(throwing: RBTranslationEngineError.sessionCancelled)
                    }
                    break
                }

                switch command {
                case let .prepare(_, reply):
                    do {
                        try await session.prepareTranslation()
                        reply.resume(returning: ())
                    } catch {
                        reply.resume(throwing: RBTranslationEngineError.translationFailed(error.localizedDescription))
                    }

                case let .translate(_, items, reply):
                    do {
                        let requests = items.map {
                            TranslationSession.Request(sourceText: $0.text, clientIdentifier: $0.id)
                        }
                        let responses = try await session.translations(from: requests)
                        let pairs = responses.map { ($0.clientIdentifier, $0.targetText) }
                        let mapped = try RBTranslationAppleEngine.mapResponses(
                            pairs,
                            expectedIDs: items.map(\.id)
                        )
                        reply.resume(returning: mapped)
                    } catch let engineError as RBTranslationEngineError {
                        reply.resume(throwing: engineError)
                    } catch {
                        reply.resume(throwing: RBTranslationEngineError.translationFailed(error.localizedDescription))
                    }
                }
            }
        }
    }
}
