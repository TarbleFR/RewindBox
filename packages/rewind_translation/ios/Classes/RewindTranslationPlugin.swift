@preconcurrency import Flutter
import Darwin
import Foundation
import UIKit

/// Sendable box allowing a `FlutterResult` callback to be delivered safely on `@MainActor`.
private struct RBFlutterReplyBox: @unchecked Sendable {
    let send: FlutterResult
    func deliver(_ value: Any?) {
        send(value)
    }
}

/// Flutter MethodChannel bridge for centralized `RewindTranslation` preferences,
/// language availability queries, model preparation (`prepareTranslation()`),
/// locale mirroring, and cache clearing.
@objc(RewindTranslationPlugin)
public final class RewindTranslationPlugin: NSObject, FlutterPlugin {
    public static func register(with registrar: any FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "rewindbox/rewind_translation",
            binaryMessenger: registrar.messenger()
        )
        let instance = RewindTranslationPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
        RBLiveTelemetryHub.shared.bootstrap()
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = (call.arguments as? [String: Any]) ?? [:]
        switch call.method {
        case "setAppLocale":
            let locale = args["locale"] as? String
            RBTranslationSettingsStore.shared.setAppLocale(locale)
            result(nil)

        case "getSettings":
            let gameId = args["gameId"] as? String
            let store = RBTranslationSettingsStore.shared
            let settings = store.settings(forGameId: gameId)
            let isOverride = store.hasOverride(forGameId: gameId)
            result(settings.toDictionary(isPerGameOverride: isOverride))

        case "saveSettings":
            let gameId = args["gameId"] as? String
            guard let raw = args["settings"] as? [String: Any] else {
                result(false)
                return
            }
            let parsed = RBTranslationSettings.fromDictionary(raw)
            if let gameId, !gameId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                RBTranslationSettingsStore.shared.saveSettings(parsed, forGameId: gameId)
            } else {
                RBTranslationSettingsStore.shared.saveGlobalDefaults(parsed)
            }
            result(true)

        case "resetGameSettings":
            let gameId = args["gameId"] as? String
            RBTranslationSettingsStore.shared.clearOverride(forGameId: gameId)
            result(true)

        case "checkLanguageAvailability":
            let source = args["sourceLanguage"] as? String
            let target = (args["targetLanguage"] as? String) ?? "fr"
            let reply = RBFlutterReplyBox(send: result)
            Task {
                let state = await RBTranslationAppleEngine.shared.checkAvailability(
                    sourceLanguage: source,
                    targetLanguage: target
                )
                await MainActor.run {
                    reply.deliver(state.rawValue)
                }
            }

        case "prepareLanguageModel":
            let source = (args["sourceLanguage"] as? String) ?? "en"
            let target = (args["targetLanguage"] as? String) ?? "fr"
            let reply = RBFlutterReplyBox(send: result)
            Task { @MainActor in
                do {
                    try await RBTranslationAppleEngine.shared.prepareLanguagePair(
                        sourceLanguage: source,
                        targetLanguage: target
                    )
                    reply.deliver(true)
                } catch {
                    reply.deliver(false)
                }
            }

        case "supportedLanguages":
            let reply = RBFlutterReplyBox(send: result)
            Task {
                let codes = await RBTranslationAppleEngine.shared.supportedLanguageCodes()
                await MainActor.run {
                    reply.deliver(codes)
                }
            }

        case "clearCache":
            let reply = RBFlutterReplyBox(send: result)
            Task {
                await RBTranslationCache.shared.clearAll()
                await MainActor.run {
                    reply.deliver(nil)
                }
            }

        case "relieveAndSnapshotHostMemory":
            let relieve = (args["relieve"] as? Bool) ?? true
            let reply = RBFlutterReplyBox(send: result)
            DispatchQueue.global(qos: .userInitiated).async {
                var relieved: Int = 0
                if relieve {
                    URLCache.shared.removeAllCachedResponses()
                    relieved = malloc_zone_pressure_relief(nil, 0)
                }
                let snap = RBLiveTelemetryClock.captureProcessSnapshot()
                let payload: [String: Any] = [
                    "footprintBytes": NSNumber(value: snap.footprintBytes),
                    "residentBytes": NSNumber(value: snap.residentBytes),
                    "compressedBytes": NSNumber(value: snap.compressedLedgerBytes),
                    "availableBytes": NSNumber(value: snap.availableBytes),
                    "physicalMemoryBytes": NSNumber(value: RBLiveTelemetryClock.physicalMemoryBytes),
                    "mallocReliefBytes": NSNumber(value: UInt64(max(0, relieved))),
                ]
                DispatchQueue.main.async {
                    reply.deliver(payload)
                }
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }
}
