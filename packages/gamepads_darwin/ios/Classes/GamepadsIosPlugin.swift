// iOS gamepad bridge for NeoStation.
//
// The GameController framework exposes stable logical elements (buttonA,
// dpad, leftThumbstick, ...). Presentation-only SF Symbol names are not an
// input protocol and are not the names understood by NeoStation's input
// translator, so this bridge emits stable logical names.
import UIKit
import GameController
import Flutter

public class GamepadsIosPlugin: NSObject, FlutterPlugin {
    let channel: FlutterMethodChannel
    private lazy var gamepads = GamepadsListener()
    private var lastEmittedValues: [String: Float] = [:]

    private static let analogKeys: Set<String> = [
        "leftthumbstickx",
        "leftthumbsticky",
        "rightthumbstickx",
        "rightthumbsticky",
        "lefttrigger",
        "righttrigger",
    ]
    private static let analogRestDeadzone: Float = 0.05
    private static let analogDeltaEpsilon: Float = 0.02
    private static let stickDigitalThreshold: Float = 0.5

    init(channel: FlutterMethodChannel) {
        self.channel = channel
        super.init()

        // Configure GameController before the listener is instantiated. The
        // listener is lazy so controllers that existed before app launch are
        // seeded only after this policy is active.
        if #available(iOS 14.5, *) {
            GCController.shouldMonitorBackgroundEvents = true
        }

        self.gamepads.listener = { [weak self] gamepadId, gamepad, element in
            self?.onGamepadEvent(
                gamepadId: gamepadId,
                gamepad: gamepad,
                element: element
            )
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )

        // GameController can populate GCController.controllers() just after
        // Flutter plugin registration on a cold launch. Rescan on the next run
        // loop and twice more shortly afterwards so a pad that was already on
        // before NeoStation launched is not missed by that race.
        scheduleStartupRescans()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "xyz.luan/gamepads",
            binaryMessenger: registrar.messenger()
        )
        let instance = GamepadsIosPlugin(channel: channel)
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "listGamepads":
            // A Dart-side refresh should always reflect the native framework's
            // current controller list, even if iOS did not deliver a connection
            // notification while NeoStation was launching or inactive.
            gamepads.rescanConnectedControllers()
            result(listGamepads())
        case "reclaimGamepads":
            // Sent by the frontend when a game session has ended, so the
            // menu gets the controller back from the engine that used it.
            lastEmittedValues.removeAll()
            gamepads.reclaimHandlers()
            result(nil)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    @objc private func applicationDidBecomeActive() {
        lastEmittedValues.removeAll()
        gamepads.rescanConnectedControllers()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.gamepads.rescanConnectedControllers()
        }
    }

    private func scheduleStartupRescans() {
        DispatchQueue.main.async { [weak self] in
            self?.gamepads.rescanConnectedControllers()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.gamepads.rescanConnectedControllers()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.gamepads.rescanConnectedControllers()
        }
    }

    private func onGamepadEvent(
        gamepadId: Int,
        gamepad: GCExtendedGamepad,
        element: GCControllerElement
    ) {
        let timestamp = Int(getTimestamp(gamepad: gamepad))
        let isAnalog = element.isAnalog
        for (key, rawValue) in getValues(gamepad: gamepad, element: element) {
            let value: Float
            if Self.analogKeys.contains(key) {
                value = abs(rawValue) < Self.analogRestDeadzone ? 0.0 : rawValue
            } else {
                value = rawValue
            }

            let cacheKey = "\(gamepadId):\(key)"
            if let previous = lastEmittedValues[cacheKey] {
                if previous == value { continue }
                if Self.analogKeys.contains(key) && value != 0.0 && previous != 0.0 {
                    let thresholdCrossed =
                        (abs(previous) <= Self.stickDigitalThreshold &&
                            abs(value) > Self.stickDigitalThreshold) ||
                        (abs(previous) > Self.stickDigitalThreshold &&
                            abs(value) <= Self.stickDigitalThreshold) ||
                        (previous < 0 && value > 0) ||
                        (previous > 0 && value < 0)
                    if !thresholdCrossed && abs(value - previous) < Self.analogDeltaEpsilon {
                        continue
                    }
                }
            } else if value == 0.0 {
                // Seed zero state once without flooding Flutter on initial idle dpad/axes.
                lastEmittedValues[cacheKey] = 0.0
                continue
            }

            lastEmittedValues[cacheKey] = value
            let arguments: [String: Any] = [
                "gamepadId": String(gamepadId),
                "time": timestamp,
                "type": isAnalog ? "analog" : "button",
                "key": key,
                "value": value,
            ]
            channel.invokeMethod("onGamepadEvent", arguments: arguments)
        }
    }

    /// Converts GameController elements into a stable vocabulary shared with
    /// NeoStation's Dart input translator. Values stay in GameController's
    /// native ranges: digital buttons [0, 1], sticks [-1, 1], triggers [0, 1].
    private func getValues(
        gamepad: GCExtendedGamepad,
        element: GCControllerElement
    ) -> [(String, Float)] {
        // Face buttons.
        if element === gamepad.buttonA { return [("a", gamepad.buttonA.value)] }
        if element === gamepad.buttonB { return [("b", gamepad.buttonB.value)] }
        if element === gamepad.buttonX { return [("x", gamepad.buttonX.value)] }
        if element === gamepad.buttonY { return [("y", gamepad.buttonY.value)] }

        // Shoulders and triggers.
        if element === gamepad.leftShoulder {
            return [("leftshoulder", gamepad.leftShoulder.value)]
        }
        if element === gamepad.rightShoulder {
            return [("rightshoulder", gamepad.rightShoulder.value)]
        }
        if element === gamepad.leftTrigger {
            return [("lefttrigger", gamepad.leftTrigger.value)]
        }
        if element === gamepad.rightTrigger {
            return [("righttrigger", gamepad.rightTrigger.value)]
        }

        // Menu/system buttons.
        if element === gamepad.buttonMenu {
            return [("menu", gamepad.buttonMenu.value)]
        }
        if let options = gamepad.buttonOptions, element === options {
            return [("view", options.value)]
        }
        if let home = gamepad.buttonHome, element === home {
            return [("home", home.value)]
        }
        if let leftStickButton = gamepad.leftThumbstickButton,
           element === leftStickButton {
            return [("leftthumbstick", leftStickButton.value)]
        }
        if let rightStickButton = gamepad.rightThumbstickButton,
           element === rightStickButton {
            return [("rightthumbstick", rightStickButton.value)]
        }

        // D-pad. Emit four digital directions so press/release state is
        // explicit, including diagonals.
        if element === gamepad.dpad ||
            element === gamepad.dpad.xAxis ||
            element === gamepad.dpad.yAxis {
            let x = gamepad.dpad.xAxis.value
            let y = gamepad.dpad.yAxis.value
            return [
                ("dpadleft", max(0.0, -x)),
                ("dpadright", max(0.0, x)),
                ("dpadup", max(0.0, y)),
                ("dpaddown", max(0.0, -y)),
            ]
        }

        // Left thumbstick.
        if element === gamepad.leftThumbstick ||
            element === gamepad.leftThumbstick.xAxis ||
            element === gamepad.leftThumbstick.yAxis {
            return [
                ("leftthumbstickx", gamepad.leftThumbstick.xAxis.value),
                ("leftthumbsticky", gamepad.leftThumbstick.yAxis.value),
            ]
        }

        // Right thumbstick.
        if element === gamepad.rightThumbstick ||
            element === gamepad.rightThumbstick.xAxis ||
            element === gamepad.rightThumbstick.yAxis {
            return [
                ("rightthumbstickx", gamepad.rightThumbstick.xAxis.value),
                ("rightthumbsticky", gamepad.rightThumbstick.yAxis.value),
            ]
        }

        return []
    }

    private func getTimestamp(gamepad: GCExtendedGamepad) -> TimeInterval {
        if #available(iOS 14.0, *) {
            return gamepad.lastEventTimestamp
        } else {
            return Date().timeIntervalSince1970
        }
    }

    private func getName(gamepad: GCExtendedGamepad) -> String {
        if #available(iOS 14.0, *) {
            let device = gamepad.device
            return maybeConcat(device?.vendorName, device?.productCategory)
                ?? "Unknown device"
        } else {
            return "Unknown device"
        }
    }

    private func listGamepads() -> [[String: Any?]] {
        return gamepads.gamepads.enumerated().map { (index, gamepad) in
            ["id": String(index), "name": getName(gamepad: gamepad)]
        }
    }

    private func maybeConcat(_ strings: String?...) -> String? {
        let nonNull = strings.compactMap { $0 }
        if nonNull.isEmpty { return nil }
        return nonNull.joined(separator: " - ")
    }
}
