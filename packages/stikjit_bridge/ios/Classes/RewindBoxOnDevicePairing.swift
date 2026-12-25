import AVFAudio
import BackgroundTasks
import Foundation
import Network
import UIKit
import UserNotifications

#if canImport(RewindBoxPairingFFI)
import RewindBoxPairingFFI
#endif

/// Original RewindBox iOS 27+ on-device Remote Pairing controller.
///
/// Uses Apple system frameworks (`NetService`, `Network`, `BackgroundTasks`,
/// `UserNotifications`, `AVFAudio`) together with RewindBox's pure-Rust FFI
/// crate (`native/rewindbox-pairing-ffi`, backed by MIT `jkcoxson/idevice`).
///
/// Security invariant: pairing files produced here are validated structurally,
/// written atomically into `Application Support/StikJIT/pairing.mobiledevicepairing`
/// with `.completeFileProtection` and `isExcludedFromBackup = true`, and are
/// NEVER exposed or exported back to Dart or the user.
final class RewindBoxOnDevicePairing: NSObject {
  static let shared = RewindBoxOnDevicePairing()

  private static let serviceType = "_remotepairing-pairable-host._tcp."
  private static let probeServiceType = "_rewindboxpairprobe._tcp"
  private static let pairingFolderName = "StikJIT"
  private static let pairingFileName = "pairing.mobiledevicepairing"
  private static let pinNotificationId = "rewindbox.on_device_pairing.pin"
  private static let doneNotificationId = "rewindbox.on_device_pairing.done"

  private static var didRegisterBackgroundTask = false
  private static let registrationLock = NSLock()

  static var pairingBackgroundTaskIdentifier: String {
    let bundleId = Bundle.main.bundleIdentifier ?? "com.neogamelab.neostation"
    return "\(bundleId).pairing"
  }

  static var isFFIBundled: Bool {
    #if canImport(RewindBoxPairingFFI)
    return true
    #else
    return false
    #endif
  }

  static var iosMajorVersion: Int {
    ProcessInfo.processInfo.operatingSystemVersion.majorVersion
  }

  static var iosVersionString: String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
  }

  static var supportsOnDevicePairing: Bool {
    isFFIBundled && iosMajorVersion >= 27
  }

  /// Registers the iOS 26+/27+ continued processing task synchronously during
  /// plugin registration (`application(_:didFinishLaunchingWithOptions:)`).
  static func registerBackgroundTaskIfNeeded() {
    registrationLock.lock()
    defer { registrationLock.unlock() }
    guard !didRegisterBackgroundTask else { return }
    didRegisterBackgroundTask = true

    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      BGTaskScheduler.shared.register(
        forTaskWithIdentifier: pairingBackgroundTaskIdentifier,
        using: nil
      ) { task in
        guard let continued = task as? BGContinuedProcessingTask else {
          task.setTaskCompleted(success: false)
          return
        }
        shared.attachContinuedTask(continued)
      }
    }
    #endif
  }

  private struct LocalizedCopy {
    let hostName: String
    let pinTitle: String
    let pinBody: String
    let doneTitle: String
    let doneBody: String
    let liveSubtitle: String
  }

  private let stateLock = NSLock()
  private let workerQueue = DispatchQueue(
    label: "com.rewindbox.ondevicepairing.worker",
    qos: .userInitiated
  )
  private var isActive = false
  private var cancelled = false
  private var eventSink: (([String: Any]) -> Void)?
  private var currentCopy = LocalizedCopy(
    hostName: "RewindBox",
    pinTitle: "RewindBox",
    pinBody: "Code : %@",
    doneTitle: "RewindBox",
    doneBody: "Pairing File installé.",
    liveSubtitle: "En attente des Réglages iOS…"
  )

  private var netService: NetService?
  private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
  private var silentPlayer: AVAudioPlayer?
  private var didActivateAudioSession = false
  private var previousAudioCategory: AVAudioSession.Category?
  private var previousAudioOptions: AVAudioSession.CategoryOptions = []
  private var activeContinuedTask: AnyObject?

  #if canImport(RewindBoxPairingFFI)
  private var activeSession: OpaquePointer?
  #endif

  var active: Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return isActive
  }

  func capabilities() -> [String: Any] {
    [
      "supported": Self.supportsOnDevicePairing,
      "iosMajorVersion": Self.iosMajorVersion,
      "iosVersion": Self.iosVersionString,
      "ffiBundled": Self.isFFIBundled,
      "active": active,
    ]
  }

  func start(
    hostName: String?,
    localizedPinTitle: String?,
    localizedPinBody: String?,
    localizedDoneTitle: String?,
    localizedDoneBody: String?,
    localizedLiveSubtitle: String?,
    onEvent: @escaping ([String: Any]) -> Void
  ) -> Result<Void, NSError> {
    guard Self.isFFIBundled else {
      return .failure(
        NSError(
          domain: "RewindBoxOnDevicePairing",
          code: 1,
          userInfo: [NSLocalizedDescriptionKey: "On-device pairing runtime is not bundled in this build."]
        )
      )
    }
    guard Self.iosMajorVersion >= 27 else {
      return .failure(
        NSError(
          domain: "RewindBoxOnDevicePairing",
          code: 2,
          userInfo: [NSLocalizedDescriptionKey: "On-device pairing requires iOS 27 or newer."]
        )
      )
    }

    stateLock.lock()
    if isActive {
      stateLock.unlock()
      return .failure(
        NSError(
          domain: "RewindBoxOnDevicePairing",
          code: 3,
          userInfo: [NSLocalizedDescriptionKey: "An on-device pairing session is already running."]
        )
      )
    }
    isActive = true
    cancelled = false
    eventSink = onEvent
    let resolvedHost = (hostName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? hostName!.trimmingCharacters(in: .whitespacesAndNewlines)
      : "RewindBox"
    currentCopy = LocalizedCopy(
      hostName: resolvedHost,
      pinTitle: localizedPinTitle?.isEmpty == false ? localizedPinTitle! : "RewindBox",
      pinBody: localizedPinBody?.isEmpty == false ? localizedPinBody! : "Code : %@",
      doneTitle: localizedDoneTitle?.isEmpty == false ? localizedDoneTitle! : "RewindBox",
      doneBody: localizedDoneBody?.isEmpty == false ? localizedDoneBody! : "Pairing File installé.",
      liveSubtitle: localizedLiveSubtitle?.isEmpty == false
        ? localizedLiveSubtitle!
        : "En attente des Réglages iOS…"
    )
    let copy = currentCopy
    stateLock.unlock()

    emit(["phase": "preparing"])
    startKeepAlive(subtitle: copy.liveSubtitle)

    workerQueue.async { [weak self] in
      self?.runSession(copy: copy)
    }
    return .success(())
  }

  func cancel() {
    stateLock.lock()
    guard isActive else {
      stateLock.unlock()
      return
    }
    cancelled = true
    #if canImport(RewindBoxPairingFFI)
    if let session = activeSession {
      rewindbox_rppair_session_cancel(session)
    }
    #endif
    stateLock.unlock()
  }

  private static let settingsDeepLinkURLStrings: [String] = [
    "App-prefs:root=Privacy&path=DEVELOPER_MODE",
    "App-prefs:root=Privacy",
    UIApplication.openSettingsURLString,
  ]

  func openSystemSettings() {
    DispatchQueue.main.async {
      Self.openNextSettingsCandidate(from: Self.settingsDeepLinkURLStrings, index: 0)
    }
  }

  private static func openNextSettingsCandidate(from candidates: [String], index: Int) {
    guard index < candidates.count else { return }
    guard let url = URL(string: candidates[index]) else {
      openNextSettingsCandidate(from: candidates, index: index + 1)
      return
    }
    UIApplication.shared.open(url, options: [:]) { success in
      if !success {
        DispatchQueue.main.async {
          openNextSettingsCandidate(from: candidates, index: index + 1)
        }
      }
    }
  }

  // MARK: - Execution

  private func runSession(copy: LocalizedCopy) {
    #if canImport(RewindBoxPairingFFI)
    requestNotificationPermissionBestEffort()
    probeLocalNetworkPermission()

    guard !isCancelled() else {
      finish(phase: "cancelled", success: false)
      return
    }

    guard let session = rewindbox_rppair_session_new() else {
      finish(
        phase: "failed",
        success: false,
        errorCode: "SESSION_ALLOC_FAILED",
        errorMessage: "Unable to initialize on-device pairing session."
      )
      return
    }

    stateLock.lock()
    activeSession = session
    let alreadyCancelled = cancelled
    stateLock.unlock()

    if alreadyCancelled {
      rewindbox_rppair_session_cancel(session)
    }

    let contextPtr = Unmanaged.passUnretained(self).toOpaque()
    var result = copy.hostName.withCString { hostC in
      "Mac17,7".withCString { modelC in
        rewindbox_rppair_session_run(
          session,
          hostC,
          modelC,
          { serviceIdPtr, port, txtKeysPtr, txtValuesPtr, txtCount, rawContext in
            guard let rawContext = rawContext, let serviceIdPtr = serviceIdPtr else { return }
            let owner = Unmanaged<RewindBoxOnDevicePairing>.fromOpaque(rawContext).takeUnretainedValue()
            let serviceId = String(cString: serviceIdPtr)
            var txtDict: [String: String] = [:]
            if let keys = txtKeysPtr, let vals = txtValuesPtr, txtCount > 0 {
              for i in 0..<txtCount {
                if let k = keys[i], let v = vals[i] {
                  txtDict[String(cString: k)] = String(cString: v)
                }
              }
            }
            owner.publishBonjourService(serviceId: serviceId, port: port, txtRecords: txtDict)
          },
          { pinPtr, rawContext in
            guard let rawContext = rawContext, let pinPtr = pinPtr else { return }
            let owner = Unmanaged<RewindBoxOnDevicePairing>.fromOpaque(rawContext).takeUnretainedValue()
            let pin = String(cString: pinPtr)
            owner.handlePinReady(pin)
          },
          contextPtr
        )
      }
    }

    defer {
      rewindbox_rppair_result_free(&result)
      stateLock.lock()
      activeSession = nil
      stateLock.unlock()
      rewindbox_rppair_session_free(session)
    }

    stopBonjourService()

    if result.status == 1 || isCancelled() {
      finish(phase: "cancelled", success: false)
      return
    }

    guard result.status == 0, let bytesPtr = result.plist_bytes, result.plist_len > 0 else {
      let message = result.error_message.map { String(cString: $0) }
        ?? "On-device pairing failed."
      finish(
        phase: "failed",
        success: false,
        errorCode: "PAIRING_FAILED",
        errorMessage: message
      )
      return
    }

    emit(["phase": "completing"])

    var payload = Data(bytes: bytesPtr, count: result.plist_len)
    defer {
      payload.resetBytes(in: 0..<payload.count)
    }

    guard Self.validateRemotePairingPlist(payload) else {
      finish(
        phase: "failed",
        success: false,
        errorCode: "PAIRING_VALIDATION_FAILED",
        errorMessage: "Generated pairing data did not contain valid Remote Pairing credentials."
      )
      return
    }

    do {
      try Self.installPairingFileAtomically(payload)
      postCompletionNotification(copy: copy)
      finish(phase: "completed", success: true, installed: true)
    } catch {
      finish(
        phase: "failed",
        success: false,
        errorCode: "PAIRING_INSTALL_FAILED",
        errorMessage: error.localizedDescription
      )
    }
    #else
    finish(
      phase: "failed",
      success: false,
      errorCode: "FFI_MISSING",
      errorMessage: "On-device pairing runtime is not bundled."
    )
    #endif
  }

  private func isCancelled() -> Bool {
    stateLock.lock()
    defer { stateLock.unlock() }
    return cancelled
  }

  private func finish(
    phase: String,
    success: Bool,
    installed: Bool = false,
    errorCode: String? = nil,
    errorMessage: String? = nil
  ) {
    stopBonjourService()
    stopKeepAlive(success: success)

    var payload: [String: Any] = ["phase": phase]
    if installed {
      payload["installed"] = true
    }
    if let errorCode = errorCode {
      payload["errorCode"] = errorCode
    }
    if let errorMessage = errorMessage {
      payload["errorMessage"] = errorMessage
    }

    emit(payload)

    stateLock.lock()
    isActive = false
    cancelled = false
    eventSink = nil
    stateLock.unlock()
  }

  private func emit(_ payload: [String: Any]) {
    stateLock.lock()
    let sink = eventSink
    stateLock.unlock()
    guard let sink = sink else { return }
    DispatchQueue.main.async {
      sink(payload)
    }
  }

  // MARK: - Bonjour & Local Network

  private func probeLocalNetworkPermission() {
    let semaphore = DispatchSemaphore(value: 0)
    let params = NWParameters.tcp
    let listener: NWListener
    do {
      listener = try NWListener(using: params)
    } catch {
      return
    }
    listener.service = NWListener.Service(type: Self.probeServiceType)
    let browser = NWBrowser(
      for: .bonjour(type: Self.probeServiceType, domain: nil),
      using: params
    )
    let queue = DispatchQueue(label: "com.rewindbox.ondevicepairing.netprobe")
    var finished = false
    let finishProbe: () -> Void = {
      guard !finished else { return }
      finished = true
      browser.cancel()
      listener.cancel()
      semaphore.signal()
    }
    listener.stateUpdateHandler = { state in
      if case .failed = state { finishProbe() }
    }
    browser.browseResultsChangedHandler = { results, _ in
      if !results.isEmpty { finishProbe() }
    }
    browser.stateUpdateHandler = { state in
      if case .failed = state { finishProbe() }
      if case .waiting = state { finishProbe() }
    }
    listener.start(queue: queue)
    browser.start(queue: queue)
    _ = semaphore.wait(timeout: .now() + 2.5)
    queue.sync {
      finishProbe()
    }
  }

  private func publishBonjourService(
    serviceId: String,
    port: UInt16,
    txtRecords: [String: String]
  ) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.isCancelled() else { return }
      self.netService?.stop()
      let service = NetService(
        domain: "",
        type: Self.serviceType,
        name: serviceId,
        port: Int32(port)
      )
      var encodedTxt: [String: Data] = [:]
      for (k, v) in txtRecords {
        if let data = v.data(using: .utf8) {
          encodedTxt[k] = data
        }
      }
      if !encodedTxt.isEmpty {
        service.setTXTRecord(NetService.data(fromTXTRecord: encodedTxt))
      }
      service.publish()
      self.stateLock.lock()
      self.netService = service
      self.stateLock.unlock()
      self.emit(["phase": "waitingForSettings"])
    }
  }

  private func stopBonjourService() {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.stateLock.lock()
      let service = self.netService
      self.netService = nil
      self.stateLock.unlock()
      service?.stop()
    }
  }

  // MARK: - PIN & Notifications

  private func handlePinReady(_ pin: String) {
    stateLock.lock()
    let copy = currentCopy
    stateLock.unlock()

    updateContinuedTaskSubtitle(String(format: copy.pinBody, pin))
    postPinNotification(pin: pin, copy: copy)
    emit([
      "phase": "pinReady",
      "pin": pin,
    ])
  }

  private func requestNotificationPermissionBestEffort() {
    let semaphore = DispatchSemaphore(value: 0)
    UNUserNotificationCenter.current().requestAuthorization(
      options: [.alert, .sound]
    ) { _, _ in
      semaphore.signal()
    }
    _ = semaphore.wait(timeout: .now() + 2.0)
  }

  private func postPinNotification(pin: String, copy: LocalizedCopy) {
    let content = UNMutableNotificationContent()
    content.title = copy.pinTitle
    content.body = String(format: copy.pinBody, pin)
    content.sound = .default
    let request = UNNotificationRequest(
      identifier: Self.pinNotificationId,
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
  }

  private func postCompletionNotification(copy: LocalizedCopy) {
    let center = UNUserNotificationCenter.current()
    center.removeDeliveredNotifications(withIdentifiers: [Self.pinNotificationId])
    let content = UNMutableNotificationContent()
    content.title = copy.doneTitle
    content.body = copy.doneBody
    content.sound = .default
    let request = UNNotificationRequest(
      identifier: Self.doneNotificationId,
      content: content,
      trigger: nil
    )
    center.add(request, withCompletionHandler: nil)
  }

  // MARK: - Background Keep-Alive (BGContinuedProcessingTask + fallback)

  #if compiler(>=6.2)
  @available(iOS 26.0, *)
  private func attachContinuedTask(_ task: BGContinuedProcessingTask) {
    stateLock.lock()
    activeContinuedTask = task
    let shouldFail = !isActive || cancelled
    let subtitle = currentCopy.liveSubtitle
    stateLock.unlock()

    task.expirationHandler = { [weak self] in
      self?.cancel()
    }

    if shouldFail {
      task.setTaskCompleted(success: false)
      stateLock.lock()
      activeContinuedTask = nil
      stateLock.unlock()
      return
    }
    task.updateTitle("RewindBox", subtitle: subtitle)
  }
  #endif

  private func updateContinuedTaskSubtitle(_ subtitle: String) {
    #if compiler(>=6.2)
    if #available(iOS 26.0, *) {
      stateLock.lock()
      let task = activeContinuedTask as? BGContinuedProcessingTask
      stateLock.unlock()
      task?.updateTitle("RewindBox", subtitle: subtitle)
    }
    #endif
  }

  private func startKeepAlive(subtitle: String) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      guard self.active && !self.isCancelled() else { return }

      #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        let request = BGContinuedProcessingTaskRequest(
          identifier: Self.pairingBackgroundTaskIdentifier,
          title: "RewindBox",
          subtitle: subtitle
        )
        request.strategy = .queue
        try? BGTaskScheduler.shared.submit(request)
      }
      #endif

      if self.backgroundTaskId == .invalid {
        self.backgroundTaskId = UIApplication.shared.beginBackgroundTask(
          withName: "RewindBoxOnDevicePairing"
        ) { [weak self] in
          self?.endBackgroundTask()
        }
      }

      self.startSilentAudioKeepAlive()
    }
  }

  private func stopKeepAlive(success: Bool) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      self.stopSilentAudioKeepAlive()
      self.endBackgroundTask()
      #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        self.stateLock.lock()
        let task = self.activeContinuedTask as? BGContinuedProcessingTask
        self.activeContinuedTask = nil
        self.stateLock.unlock()
        task?.setTaskCompleted(success: success)
      }
      #endif
    }
  }

  private func endBackgroundTask() {
    guard backgroundTaskId != .invalid else { return }
    UIApplication.shared.endBackgroundTask(backgroundTaskId)
    backgroundTaskId = .invalid
  }

  private func startSilentAudioKeepAlive() {
    guard silentPlayer == nil else { return }
    do {
      let session = AVAudioSession.sharedInstance()
      previousAudioCategory = session.category
      previousAudioOptions = session.categoryOptions
      didActivateAudioSession = true
      try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
      try session.setActive(true)
      let wav = Self.makeSilentWavData()
      let player = try AVAudioPlayer(data: wav)
      player.numberOfLoops = -1
      player.volume = 0.0
      player.prepareToPlay()
      player.play()
      silentPlayer = player
    } catch {
      // Best-effort keep-alive only; BGContinuedProcessingTask / beginBackgroundTask still apply.
    }
  }

  private func stopSilentAudioKeepAlive() {
    if let player = silentPlayer {
      player.stop()
      silentPlayer = nil
    }
    if didActivateAudioSession {
      didActivateAudioSession = false
      let session = AVAudioSession.sharedInstance()
      let targetCategory: AVAudioSession.Category
      let targetOptions: AVAudioSession.CategoryOptions
      if let prev = previousAudioCategory, prev != .playback {
        targetCategory = prev
        targetOptions = previousAudioOptions
      } else {
        targetCategory = .ambient
        targetOptions = [.mixWithOthers]
      }
      previousAudioCategory = nil
      previousAudioOptions = []

      if UIApplication.shared.applicationState == .background {
        try? session.setCategory(targetCategory, mode: .default, options: targetOptions)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
      } else {
        // Never deactivate the shared AVAudioSession while RewindBox is in the
        // foreground: doing so silences SoLoud navigation SFX without firing
        // another AppLifecycleState.resumed notification.
        if session.category != targetCategory ||
          session.mode != .default ||
          session.categoryOptions != targetOptions
        {
          try? session.setCategory(targetCategory, mode: .default, options: targetOptions)
        }
        try? session.setActive(true)
      }
    }
  }

  private static func makeSilentWavData() -> Data {
    let sampleRate: UInt32 = 8000
    let channels: UInt16 = 1
    let bitsPerSample: UInt16 = 16
    let samples = Int(sampleRate / 4)
    let dataSize = UInt32(samples * Int(channels) * Int(bitsPerSample / 8))
    let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
    let blockAlign = channels * (bitsPerSample / 8)

    var data = Data()
    data.append(contentsOf: Array("RIFF".utf8))
    appendLE32(&data, 36 + dataSize)
    data.append(contentsOf: Array("WAVE".utf8))
    data.append(contentsOf: Array("fmt ".utf8))
    appendLE32(&data, 16)
    appendLE16(&data, 1) // PCM
    appendLE16(&data, channels)
    appendLE32(&data, sampleRate)
    appendLE32(&data, byteRate)
    appendLE16(&data, blockAlign)
    appendLE16(&data, bitsPerSample)
    data.append(contentsOf: Array("data".utf8))
    appendLE32(&data, dataSize)
    data.append(Data(count: Int(dataSize)))
    return data
  }

  private static func appendLE16(_ data: inout Data, _ value: UInt16) {
    var v = value.littleEndian
    Swift.withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
  }

  private static func appendLE32(_ data: inout Data, _ value: UInt32) {
    var v = value.littleEndian
    Swift.withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
  }

  // MARK: - Strict Validation & Private Atomic Install

  static func validateRemotePairingPlist(_ data: Data) -> Bool {
    guard data.count >= 64 else { return false }
    guard let plist = try? PropertyListSerialization.propertyList(
      from: data,
      options: [],
      format: nil
    ) as? [String: Any] else {
      return false
    }
    guard let identifier = plist["identifier"] as? String,
          !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let publicKey = plist["public_key"] as? Data,
          publicKey.count == 32,
          let privateKey = plist["private_key"] as? Data,
          privateKey.count == 32 else {
      return false
    }
    return true
  }

  private static func installPairingFileAtomically(_ data: Data) throws {
    let fm = FileManager.default
    let appSupport = try fm.url(
      for: .applicationSupportDirectory,
      in: .userDomainMask,
      appropriateFor: nil,
      create: true
    )
    let directory = appSupport.appendingPathComponent(pairingFolderName, isDirectory: true)
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    var destination = directory.appendingPathComponent(pairingFileName, isDirectory: false)
    try data.write(to: destination, options: [.atomic, .completeFileProtection])
    var resourceValues = URLResourceValues()
    resourceValues.isExcludedFromBackup = true
    try? destination.setResourceValues(resourceValues)
  }
}
