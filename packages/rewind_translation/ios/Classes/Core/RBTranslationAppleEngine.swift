import Foundation
import SwiftUI
import Translation
import UIKit

public enum RBTranslationEngineError: Error, Sendable, Equatable {
    case unsupportedLanguagePair
    case hostUnavailable
    case sessionCancelled
    case mismatchedResponse
    case translationFailed(String)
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
}

/// Non-key overlay window hosting the invisible 1x1 SwiftUI `.translationTask` bridge.
/// Created lazily ONLY when translation is actually enabled or a user requests model preparation,
/// and never intercepts touches except when Apple presents a system language-pack download sheet.
@MainActor
private final class RBTranslationHostWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard rootViewController?.presentedViewController != nil else { return nil }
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
/// Architecture highlights:
/// - Maintains a warm persistent `.translationTask(configuration)` per active `(source, target)` pair
///   so gameplay dialogue batches reuse the session with minimal latency and zero view churn.
/// - `TranslationSession` never escapes its `.translationTask` closure (100% Swift 6 concurrency-safe).
/// - Strict `clientIdentifier` matching maps every response back to its original OCR block ID.
/// - Zero window / SwiftUI allocations when translation is disabled.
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
    private let batchTimeout: Duration

    public init(batchTimeout: Duration = .seconds(25)) {
        self.batchTimeout = batchTimeout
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

        ensureHostAttached()
        ensureWarmSession(sourceLanguage: src, targetLanguage: dst)
        guard let continuation = streamContinuation else {
            throw RBTranslationEngineError.hostUnavailable
        }

        let timeoutDuration = batchTimeout
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, any Error>) in
            let box = RBTranslationOnceBox<Void>(reply)
            let timeoutTask = Task {
                do { try await Task.sleep(for: timeoutDuration) } catch { return }
                box.resume(throwing: RBTranslationEngineError.hostUnavailable)
            }
            box.setOnComplete { timeoutTask.cancel() }
            continuation.yield(.prepare(id: UUID(), reply: box))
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
        streamContinuation?.finish()
        streamContinuation = nil
        activeStream = nil
        activeSession = nil
        hostWindow?.isHidden = true
        hostWindow?.rootViewController = nil
        hostWindow = nil
    }

    func commandStream(for sessionID: UUID) -> AsyncStream<WorkCommand>? {
        guard activeSession?.sessionID == sessionID else { return nil }
        return activeStream
    }

    private func executeBatch(
        items: [(id: String, text: String)],
        sourceLanguage: String?,
        targetLanguage: String
    ) async throws -> [String: String] {
        if let sourceLanguage {
            let availability = await checkAvailability(
                sourceLanguage: sourceLanguage,
                targetLanguage: targetLanguage
            )
            if availability == .unsupported {
                throw RBTranslationEngineError.unsupportedLanguagePair
            }
        }

        ensureHostAttached()
        guard hostWindow != nil else {
            throw RBTranslationEngineError.hostUnavailable
        }
        ensureWarmSession(sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
        guard let continuation = streamContinuation else {
            throw RBTranslationEngineError.hostUnavailable
        }

        let timeoutDuration = batchTimeout
        return try await withCheckedThrowingContinuation { (reply: CheckedContinuation<[String: String], any Error>) in
            let box = RBTranslationOnceBox<[String: String]>(reply)
            let timeoutTask = Task {
                do { try await Task.sleep(for: timeoutDuration) } catch { return }
                box.resume(throwing: RBTranslationEngineError.hostUnavailable)
            }
            box.setOnComplete { timeoutTask.cancel() }
            continuation.yield(.translate(id: UUID(), items: items, reply: box))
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

        hostWindow?.isHidden = true
        hostWindow?.rootViewController = nil
        hostWindow = nil

        let host = UIHostingController(rootView: RBTranslationSwiftUIHost(engine: self))
        host.view.backgroundColor = .clear
        let window = RBTranslationHostWindow(windowScene: scene)
        window.windowLevel = .normal + 1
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
        .frame(width: 1, height: 1)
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
