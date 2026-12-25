import Flutter
import Foundation

/// Shared LocalDevVPN route probe and iOS 27+ on-device Remote Pairing bridge.
/// Embedded engines own their JIT transactions.
/// The retired external MeloNX launch method is no longer registered.
public final class NeoStationStikjitBridgePlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private static var eventSink: FlutterEventSink?
  private static let eventSinkLock = NSLock()

  public static func register(with registrar: FlutterPluginRegistrar) {
    RewindBoxOnDevicePairing.registerBackgroundTaskIfNeeded()
    let instance = NeoStationStikjitBridgePlugin()
    let channel = FlutterMethodChannel(name: "neostation/stikjit", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: channel)

    let eventChannel = FlutterEventChannel(
      name: "neostation/stikjit/pairing_events",
      binaryMessenger: registrar.messenger()
    )
    eventChannel.setStreamHandler(instance)
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    Self.eventSinkLock.lock()
    Self.eventSink = events
    Self.eventSinkLock.unlock()
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    Self.eventSinkLock.lock()
    Self.eventSink = nil
    Self.eventSinkLock.unlock()
    return nil
  }

  private static func emitPairingEvent(_ payload: [String: Any]) {
    eventSinkLock.lock()
    let sink = eventSink
    eventSinkLock.unlock()
    sink?(payload)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "probeLocalDevVpnRoute" {
      LocalDevVpnRouteProbe.probe { response in result(response) }
      return
    }

    switch call.method {
    case "getOnDevicePairingCapabilities":
      result(RewindBoxOnDevicePairing.shared.capabilities())
    case "startOnDevicePairing":
      let args = call.arguments as? [String: Any]
      let outcome = RewindBoxOnDevicePairing.shared.start(
        hostName: args?["hostName"] as? String,
        localizedPinTitle: args?["localizedPinTitle"] as? String,
        localizedPinBody: args?["localizedPinBody"] as? String,
        localizedDoneTitle: args?["localizedDoneTitle"] as? String,
        localizedDoneBody: args?["localizedDoneBody"] as? String,
        localizedLiveSubtitle: args?["localizedLiveSubtitle"] as? String,
        onEvent: { payload in Self.emitPairingEvent(payload) }
      )
      switch outcome {
      case .success:
        result(["started": true])
      case .failure(let error):
        result(FlutterError(
          code: "on_device_pairing_unavailable",
          message: error.localizedDescription,
          details: ["errorCode": error.code]
        ))
      }
    case "cancelOnDevicePairing":
      RewindBoxOnDevicePairing.shared.cancel()
      result(["cancelled": true])
    case "openSystemSettings":
      RewindBoxOnDevicePairing.shared.openSystemSettings()
      result(true)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}
