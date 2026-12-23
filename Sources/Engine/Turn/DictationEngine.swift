// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit

/// Runs one dictation at a time. State is confined by queue, not by actors: main owns the gesture,
/// `sessionQueue` the finishing turn, and `settle()` is its only paste-or-error path. Both read
/// `isProcessing`, under `processingLock`. Nothing on main ever waits for `sessionQueue`.
public final class DictationEngine: @unchecked Sendable {
  typealias RestAnswer = (text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?)
  typealias RestResult = Result<RestAnswer, Error>
  typealias RestAudio = (data: Data, mimeType: String)
  typealias RestTranscribe = (RestAudio, @escaping (RestResult) -> Void) -> CancellableRequest
  private typealias Timer = ReferenceWritableKeyPath<DictationEngine, DispatchWorkItem?>

  public static let noSpeechMessage = "No speech detected"
  static let sessionLimitMargin = 15.0
  /// A chord's second key lands within about 120 ms, so Fn plus Delete never flashes the pill.
  static let startingNoticeDelay: TimeInterval = 0.12
  /// A press this soon after key-up is a bounce. A later one cancels a turn stuck on the network.
  static let cancelPressGraceSec: TimeInterval = 1.0
  /// The shortcut's own click fills 1-2 speech frames of 20 ms; the shortest word fills five.
  private static let silentClipPeakDb = -55.0
  private static let silentClipMaxSpeechFrames = 2
  /// Below this, a live "no speech" is final: the backup model invents greetings from room tone.
  private static let wsNoSpeechTrustFrames = 5

  // MARK: Shared state

  /// Main-thread-only gate for the setup shortcut test.
  public var acceptsNewCaptures = true
  public weak var delegate: DictationEngineDelegate? {
    didSet { configureLog(privacyMode: config.privacyMode) }
  }
  let delivery: Delivery
  private var isHeadless: Bool { if case .sink = delivery { true } else { false } }

  private let liveClientLock = NSLock()
  private var liveRoute: LiveRoute
  private var currentRoute: LiveRoute { liveClientLock.withLock { liveRoute } }
  var config: EngineConfiguration { currentRoute.configuration }
  var liveClient: GeminiLiveClient? { currentRoute.client }
  var history: HistoryStore? { currentRoute.history }
  public var isLiveReady: Bool { liveClient?.isReady ?? false }
  private let hotLock = NSLock()
  private var hotSettings: HotSettings
  var hot: HotSettings { hotLock.withLock { hotSettings } }

  /// Guards the four fields below it.
  let processingLock = NSLock()
  /// Set on main at key-up, before the trailing capture drains. Every pipeline exit clears it.
  var isProcessing = false
  private var stopping = false
  private var refusedPresses = 0
  private var lastCaptureEndUptime: TimeInterval?
  private var isBusy: Bool { processingLock.withLock { isProcessing } }
  private var isStopping: Bool { processingLock.withLock { stopping } }
  public var busyPressCount: Int { processingLock.withLock { refusedPresses } }

  // MARK: Collaborators, replaceable in tests

  let audioCapture: AudioCaptureEngine
  private var hotkeyManager: HotkeyManager?
  private var correctionWatcher: CorrectionWatcher?
  var makeLiveClient: (EngineConfiguration) -> GeminiLiveClient? = DictationEngine.liveClient(for:)
  var frontmostApps = FrontmostAppCache()
  var clipboard = ClipboardDelivery()
  var hasReadySnapshot: () -> Bool = { TextInjector.hasReadySnapshot() }
  var isSecureInputActive: () -> Bool = { SecureInputMonitor.isActive }
  var isAccessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
  var playReleaseSound: (Float) -> Void = { SoundManager.playReleaseSound(volumeScale: $0) }
  var scheduleRejectedTurnUI: (@escaping () -> Void) -> Void = {
    DispatchQueue.main.async(execute: $0)
  }
  /// sessionQueue-only. Gets no process in front once the turn may no longer deliver.
  lazy var directInjector = AXTextInjector(
    provider: SystemAXProvider(currentPID: { [weak self] in
      guard let self, self.mayDeliver else { return nil }
      return self.frontmostApps.verifiedDirectInsertionPID()
    }))
  var restTranscribe: RestTranscribe?
  lazy var postProcessingStage = PostProcessingStage(queue: sessionQueue)

  // MARK: Main-thread-only gesture state

  var pipelineStarted = false
  private var pendingLiveConfiguration: EngineConfiguration?
  /// False after a refused key-down, whose key-up must not paste the previous buffer again.
  private var captureActive = false
  private var capturePending = false
  var captureGeneration: UInt64 = 0
  private var pendingTurn: TurnContext
  /// The hold outlasted HOLD_TO_LOCK: its release is ignored and the next key-down finishes.
  private var turnLocked = false
  private var lockWorkItem: DispatchWorkItem?
  private var lockLimitWorkItem: DispatchWorkItem?
  private var sessionLimitWorkItem: DispatchWorkItem?
  private var startingNoticeWorkItem: DispatchWorkItem?
  private var pendingDuckItem: DispatchWorkItem?
  var micIdleWorkItem: DispatchWorkItem?
  private var lastKeyUpTime: TimeInterval = 0
  private var loggedMicrophoneDenied = false
  private var powerObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

  // MARK: sessionQueue-only turn state

  let sessionQueue = DispatchQueue(label: "com.adhishthite.tok.session", qos: .userInteractive)
  // Work that would hold up a cancel, a timer or a route's answer on sessionQueue.
  private let finalizeQueue = DispatchQueue(
    label: "com.adhishthite.tok.finalize", qos: .userInteractive)
  let restQueue = DispatchQueue(label: "com.adhishthite.tok.rest", qos: .userInteractive)
  let probeQueue = DispatchQueue(label: "com.adhishthite.tok.probe", qos: .userInitiated)

  var turn: TurnContext
  var evidence = TurnEvidence()
  private var finalizing = false
  private var cancelledWhileFinalizing = false
  private var currentTurnId: UInt64 = 0
  var turnSettled = false
  private var pendingFallbackTimer: DispatchWorkItem?
  private var pendingTurnDeadline: DispatchWorkItem?
  private var pendingProgressNotice: DispatchWorkItem?
  private var pendingRetiredCleanups: [UUID: (workItem: DispatchWorkItem, cleanup: () -> Void)] =
    [:]
  // Which routes can still answer. A failed hedge must not end a turn the live route can finish.
  var wsCommitInFlight = false
  var wsTerminal = false
  var restTerminal = false
  var lastRestError: Error?
  var restReturnedEmpty = false
  var restResent = false
  // Once a transcript reached settle(), Escape copies it instead of destroying it.
  private var turnHasResult = false
  private var turnCopyOnlyRequested = false
  private var turnPCM: Data?
  private(set) var turnRestAudio: RestAudio?
  var pendingRestRequest: CancellableRequest?
  var restAttemptStart: TimeInterval?
  private var preparedTarget: AXTextInjector.PreparedTarget?
  private var consecutiveNoSpeechTurns = 0

  // MARK: - Setup

  public init(config: EngineConfiguration, delivery: Delivery = .paste) {
    self.delivery = delivery
    hotSettings = HotSettings(config)
    audioCapture = AudioCaptureEngine(
      preRollMs: config.preRollMs, chunkMs: config.chunkMs, silenceFlushMs: config.silenceFlushMs,
      inputDevice: config.inputDevice)
    let route = LiveRoute(
      configuration: config, client: Self.liveClient(for: config),
      history: config.historyEnabled ? HistoryStore(config: config) : nil)
    liveRoute = route
    turn = Self.idleTurn(route)
    pendingTurn = turn
    wire(route.history)
    wireUsage(route)
    if config.learnCorrections, !config.historyEnabled {
      Log.warn("LEARN", "Corrections are not saved while Save dictation history is off.")
    }
    correctionWatcher = Self.correctionWatcher(for: route)
  }

  static func liveClient(for config: EngineConfiguration) -> GeminiLiveClient? {
    guard config.enableLiveWebSocket, !config.geminiApiKey.isEmpty else { return nil }
    return GeminiLiveClient(
      apiKey: config.geminiApiKey, model: config.geminiLiveModel,
      smartTranscription: config.smartTranscription, languageCodes: config.languageCodes,
      customVocabulary: config.recognitionVocabulary, vadMode: config.vadMode,
      vadSilenceMs: config.vadSilenceMs, endpointAligned: config.wsEndpointAligned)
  }

  private static func correctionWatcher(for route: LiveRoute) -> CorrectionWatcher? {
    guard route.configuration.learnCorrections, let history = route.history else { return nil }
    return CorrectionWatcher(config: route.configuration, history: history)
  }

  private static func idleTurn(_ route: LiveRoute) -> TurnContext {
    TurnContext(
      turnID: 0, target: nil, configuration: route.configuration,
      settings: HotSettings(route.configuration), liveClient: route.client, keyDownUptime: 0)
  }

  private func wire(_ history: HistoryStore?) {
    history?.onError = { [weak self] message in self?.emitOnMain(.historyError(message)) }
  }

  /// History pairs late counts with prices captured at key-down for this token.
  private func wireUsage(_ route: LiveRoute) {
    route.client?.onTrailingUsageUpdate = {
      [weak history = route.history] token, inputTokens, outputTokens in
      history?.updateTurnUsage(
        token: token,
        usage: TurnUsage(
          inputTokens: inputTokens, outputTokens: outputTokens, transcriptionCostUSD: nil))
    }
  }

  private func wireEvents(_ client: GeminiLiveClient) {
    client.onLiveTextUpdate =
      MainQueueDelivery<String> { [weak self] in self?.emit(.liveText($0)) }.submit
    client.onAuthRejected = { [weak self, weak client] in
      self?.reportLiveRejection(client, message: "API key rejected. Check the key in Settings.")
    }
    client.onSetupRejected = { [weak self, weak client] in
      self?.reportLiveRejection(
        client, message: "Live setup rejected. Check the live model and vocabulary in Settings.")
    }
    client.onConnectionEvent = { [weak self] kind, turnOpen, socketAgeS in
      self?.history?.recordConnectionEvent(kind: kind, turnOpen: turnOpen, socketAgeS: socketAgeS)
    }
  }

  // Only the arbiter may end an active turn. REST can still deliver its transcript.
  private func reportLiveRejection(_ client: GeminiLiveClient?, message: String) {
    onMain { [weak client] engine in
      guard let client, client === engine.liveClient, !engine.isStopping else { return }
      if engine.capturePending || engine.captureActive || engine.isBusy {
        engine.emit(.processingStatus("Live unavailable. Using backup route."))
      } else {
        engine.emit(.failure(message))
      }
    }
  }

  /// Main thread. Waits for a turn in progress, which finishes on its own client and settings.
  public func applyLiveConfiguration(_ configuration: EngineConfiguration) {
    guard !isStopping else { return }
    pendingLiveConfiguration = configuration
    applyPendingLiveConfiguration()
  }

  private func applyPendingLiveConfiguration() {
    guard let configuration = pendingLiveConfiguration, !isStopping, !capturePending,
      !captureActive, !isBusy
    else { return }
    pendingLiveConfiguration = nil
    let previous = currentRoute
    let old = previous.configuration
    // The store stamps the streaming settings on every row, so a change to one needs a new store.
    let keepsHistory =
      old.chunkMs == configuration.chunkMs && old.silenceFlushMs == configuration.silenceFlushMs
      && old.wsEndpointAligned == configuration.wsEndpointAligned
    let replacesHistory = !keepsHistory && previous.history != nil
    let next = LiveRoute(
      configuration: configuration, client: makeLiveClient(configuration),
      history: replacesHistory ? HistoryStore(config: configuration) : previous.history)
    if replacesHistory { wire(next.history) }
    wireUsage(next)
    if pipelineStarted, let client = next.client { wireEvents(client) }
    liveClientLock.withLock { liveRoute = next }
    pendingTurn = Self.idleTurn(next)
    audioCapture.applyStreaming(
      chunkMs: configuration.chunkMs, silenceFlushMs: configuration.silenceFlushMs)
    correctionWatcher?.cancelPending()
    correctionWatcher = Self.correctionWatcher(for: next)
    logVocabularySize(configuration)
    if pipelineStarted { next.client?.connect() }
    Log.info("SETTINGS", "Live settings applied without restarting the engine.")
    // Behind everything the previous turn queued. Closing a store waits, so never on main.
    sessionQueue.async { [self] in
      turn = Self.idleTurn(next)
      let oldHistory = keepsHistory ? nil : previous.history
      guard let client = previous.client, client.retireForUsage() else {
        previous.client?.shutdown()
        oldHistory?.close()
        return
      }
      // The retired socket may still supply usage for a row in the old store.
      let id = UUID()
      let cleanup = {
        client.shutdown()
        oldHistory?.close()
      }
      let item = DispatchWorkItem { [weak self] in
        self?.pendingRetiredCleanups.removeValue(forKey: id)?.cleanup()
      }
      pendingRetiredCleanups[id] = (item, cleanup)
      sessionQueue.asyncAfter(
        deadline: .now() + GeminiLiveClient.retiredUsageGraceSeconds, execute: item)
    }
  }

  private func logVocabularySize(_ config: EngineConfiguration) {
    let recommended = EngineConfiguration.vocabularyRecommended
    let advice = "Recognition works best near \(recommended) terms."
    if config.customVocabularyDropped > 0 {
      let dropped = "\(config.customVocabularyDropped) terms beyond the limit were not sent."
      Log.warn("VOCAB", "\(dropped) \(advice)")
    } else if config.recognitionVocabulary.count > recommended {
      Log.info("VOCAB", "\(config.recognitionVocabulary.count) vocabulary terms sent. \(advice)")
    }
  }

  private func configureLog(privacyMode: Bool) {
    Log.configure(delegate: delegate, apiKey: config.geminiApiKey, privacyMode: privacyMode)
  }

  public func applyHotSettings(from configuration: EngineConfiguration) {
    hotLock.withLock { hotSettings = HotSettings(configuration) }
    // Also ends a warm hold in progress. Every key-down clears the item, so none is in use.
    if configuration.micWarmHoldSeconds == 0, micIdleWorkItem != nil { releaseOnDemandMicrophone() }
    configureLog(privacyMode: configuration.privacyMode)
  }

  // MARK: - Start and stop

  public func start() {
    SoundManager.prepare()
    logVocabularySize(config)
    NetworkMonitor.shared.start()
    let permissions = PermissionChecker.verifyAll()
    guard permissions.accessibility, permissions.microphone, CGPreflightListenEventAccess() else {
      return emit(.failure("Grant microphone, Accessibility, and Input Monitoring access in Tok."))
    }
    guard !config.geminiApiKey.isEmpty else {
      return emit(.failure("Add a Gemini API key to start dictating."))
    }
    startPipeline()
    let hotkey = HotkeyManager(
      binding: HotkeyManager.KeyBinding.from(string: config.hotkey), mode: config.hotkeyMode)
    hotkey.onKeyDown = { [weak self] in self?.handleKeyDown() }
    hotkey.onKeyUp = { [weak self] eventTime in self?.handleKeyUp(eventTime: eventTime) }
    hotkey.onChord = { [weak self] in self?.handleChord() }
    hotkey.onCancelKey = { [weak self] in self?.handleCancel(source: "escape") }
    guard hotkey.start() else {
      Log.error("HOTKEY", "Could not detect the shortcut.")
      return emit(.failure("Enable Input Monitoring and Accessibility for Tok."))
    }
    hotkeyManager = hotkey
    emit(.ready)
  }

  /// Main thread. Starts a `.sink` engine for the latency harness, with no global shortcut.
  public func startHeadless() -> Bool {
    precondition(isHeadless, "startHeadless requires a .sink delivery")
    NetworkMonitor.shared.start()
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      !config.geminiApiKey.isEmpty
    else { return false }
    startPipeline()
    emit(.ready)
    return true
  }

  public func harnessKeyDown() {
    precondition(isHeadless, "harnessKeyDown requires a .sink delivery")
    handleKeyDown()
  }
  public func harnessKeyUp() {
    precondition(isHeadless, "harnessKeyUp requires a .sink delivery")
    handleKeyUp()
  }

  private func startPipeline() {
    pipelineStarted = true
    audioCapture.onCaptureInterrupted = { [weak self] _ in
      guard let self, self.captureActive else { return }
      self.turnLocked = false
      self.handleKeyUp(finish: "input_interrupted")
    }
    if !audioCapture.setup(startImmediately: config.keepMicrophoneWarm) {
      Log.warn("MIC", "Microphone unavailable; recovery will retry.")
    }
    if !config.keepMicrophoneWarm { audioCapture.prepareInput { _ in } }
    scheduleMicIdleRelease()
    audioCapture.onAudioChunkLevels = { [weak self] chunk, levels in
      self?.liveClient?.sendAudioChunk(chunk, frameLevels: levels)
    }
    audioCapture.onAudioLevel =
      MainQueueDelivery<Double> { [weak self] in self?.emit(.audioLevel($0)) }.submit
    if let liveClient {
      wireEvents(liveClient)
      liveClient.connect(reason: "startup")
    }
    GeminiHTTPClient.prewarm(apiKey: config.geminiApiKey)
    registerPowerObservers()
  }

  /// A socket can survive sleep half-dead, accepting sends and never answering, so it is parked.
  func registerPowerObservers(
    workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
    distributed: NotificationCenter = DistributedNotificationCenter.default()
  ) {
    func observe(
      _ name: Notification.Name, on center: NotificationCenter,
      _ action: @escaping (DictationEngine) -> Void
    ) {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        if let self { action(self) }
      }
      powerObservers.append((center, token))
    }
    observe(NSWorkspace.willSleepNotification, on: workspace) {
      $0.audioCapture.suspendEngine()
      Log.info("POWER", "System sleeping - mic released.")
    }
    observe(NSWorkspace.didWakeNotification, on: workspace) {
      Log.info("POWER", "System woke - live session parked until the next dictation.")
      $0.liveClient?.parkAfterSystemWake()
    }
    observe(Notification.Name("com.apple.screenIsLocked"), on: distributed) {
      $0.liveClient?.park()
    }
  }

  /// Only `terminating` holds up main, briefly: an exit would leave the output volume ducked.
  public func stop(terminating: Bool = false) {
    processingLock.withLock { stopping = true }
    pendingLiveConfiguration = nil
    (capturePending, captureActive, turnLocked) = (false, false, false)
    captureGeneration &+= 1
    cancelHoldTimers()
    cancel(\.startingNoticeWorkItem, \.micIdleWorkItem, \.pendingDuckItem)
    correctionWatcher?.cancelPending()
    for observer in powerObservers { observer.center.removeObserver(observer.token) }
    powerObservers.removeAll()
    hotkeyManager?.stop()
    audioCapture.stopEngine()
    if terminating {
      AudioDucker.shared.restoreAndWait()
      TextInjector.flushOnTermination(timeout: 0.5)
    } else {
      AudioDucker.shared.restore()
    }
    let done: DispatchSemaphore? = terminating ? DispatchSemaphore(value: 0) : nil
    sessionQueue.async { [self] in
      retireTurn()
      for entry in pendingRetiredCleanups.values {
        entry.workItem.cancel()
        entry.cleanup()
      }
      pendingRetiredCleanups.removeAll()
      liveClient?.shutdown()
      releaseTurnAudio()
      history?.close()
      done?.signal()
    }
    if let done { _ = done.wait(timeout: .now() + 0.5) }
  }

  // MARK: - Microphone release (main thread)

  /// Every turn ends here. Applies what waited for it, then releases the microphone when idle.
  private func scheduleMicIdleRelease() {
    updateShortcutTurnState()
    guard !captureActive, !capturePending, !isBusy else { return }
    TextInjector.discardPreparedClipboard()
    audioCapture.applyPendingReselect()
    applyPendingLiveConfiguration()
    guard config.keepMicrophoneWarm else {
      // A warm hold armed by this turn's speech outlives the turn and releases the mic itself.
      if micIdleWorkItem == nil { audioCapture.suspendEngine() }
      return
    }
    cancel(\.micIdleWorkItem)
    guard config.micIdleTimeoutSec > 0 else { return }
    arm(\.micIdleWorkItem, after: Double(config.micIdleTimeoutSec)) { engine in
      engine.audioCapture.suspendEngine { [weak engine] in
        guard let engine, !engine.capturePending, !engine.captureActive, !engine.isStopping else {
          return
        }
        engine.emit(.microphoneReleased)
        Log.info("MIC", "Microphone released after inactivity.")
      }
    }
  }

  /// Releases a microphone that opens on demand, now or after MIC_WARM_HOLD_SECONDS.
  private func releaseOnDemandMicrophone(holdAfterSpeech: Bool = false) {
    guard !config.keepMicrophoneWarm, !captureActive, !capturePending else { return }
    cancel(\.micIdleWorkItem)
    // Read here, not on sessionQueue, so a hold that Settings just turned off is never armed.
    let holdSeconds = holdAfterSpeech && !isStopping ? hot.micWarmHoldSeconds : 0
    guard holdSeconds > 0 else { return audioCapture.suspendEngine() }
    arm(\.micIdleWorkItem, after: Double(holdSeconds)) { engine in
      engine.audioCapture.suspendEngine()
      Log.debug("MIC", "Microphone released after the warm hold.")
    }
  }

  // MARK: - The gesture (main thread)

  /// Toggle mode already maps press/press to start/stop, so a lock would swallow its stop press.
  private var holdToLockInterval: TimeInterval? {
    config.holdToLockSec > 0 && config.hotkeyMode != "toggle" ? config.holdToLockSec : nil
  }

  private func updateShortcutTurnState() {
    hotkeyManager?.setTurnActive(capturePending || captureActive || turnLocked || isBusy)
  }

  private func refusePress(_ message: String) -> Bool {
    if hot.soundFeedback { SoundManager.playErrorSound() }
    emit(.failure(message))
    return false
  }

  private func handleKeyDown() {
    guard !isStopping else { return }
    defer {
      if !captureActive && !capturePending { hotkeyManager?.resetToggle() }
      updateShortcutTurnState()
    }
    // Stands in for the ignored release. Its own key-up finds captureActive false.
    if turnLocked {
      turnLocked = false
      return handleKeyUp(finish: "lock_press")
    }
    let (busy, refused) = processingLock.withLock {
      if isProcessing { refusedPresses += 1 }
      return (isProcessing, refusedPresses)
    }
    if busy {
      let sinceKeyUp = Self.now - lastKeyUpTime
      let isBounce = sinceKeyUp < Self.cancelPressGraceSec
      let detail =
        "action=\(isBounce ? "wait" : "cancel") since_key_up_ms=\(Int(sinceKeyUp * 1000))"
      Log.info("HOTKEY", "busy_press count=\(refused) \(detail)")
      return isBounce ? emit(.busy) : handleCancel(source: "press")
    }
    guard acceptsNewCaptures, !capturePending, !captureActive, passesKeyDownGates() else { return }
    cancel(\.micIdleWorkItem)
    let keyDownUptime = Self.now
    let previousCaptureEnd = processingLock.withLock { lastCaptureEndUptime }
    capturePending = true
    captureGeneration &+= 1
    let generation = captureGeneration
    let micWasWarm = audioCapture.isEngineRunning
    let client = liveClient
    pendingTurn = TurnContext(
      turnID: generation,
      target: NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
      configuration: config, settings: hot, liveClient: client, keyDownUptime: keyDownUptime,
      keyDownEpoch: Date().timeIntervalSince1970, micStateAtKeydown: micWasWarm ? "warm" : "cold",
      msSincePrevCapture: previousCaptureEnd.map { (keyDownUptime - $0) * 1000 },
      socket: client?.socketStateAtKeydown, input: audioCapture.currentInput)
    client?.wakeIfParked()
    if !micWasWarm {
      arm(\.startingNoticeWorkItem, after: Self.startingNoticeDelay) { engine in
        guard engine.captureGeneration == generation, engine.capturePending || engine.captureActive
        else { return }
        engine.pendingTurn.startingNoticeShown = true
        engine.emit(.starting)
      }
    }
    audioCapture.ensureReady { [weak self] ready in
      guard let self, self.capturePending, self.captureGeneration == generation else { return }
      self.capturePending = false
      self.cancel(\.startingNoticeWorkItem)
      if ready { return self.beginCapture() }
      self.hotkeyManager?.resetToggle()
      _ = self.refusePress("Microphone unavailable. Try again.")
      self.scheduleMicIdleRelease()
    }
  }

  private func passesKeyDownGates() -> Bool {
    if isSecureInputActive() {
      Log.warn("SECURE", "Dictation blocked: secure input held by \(Self.secureInputHolder).")
      return refusePress("Secure input active. Dictation blocked.")
    }
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      if !loggedMicrophoneDenied { Log.error("MIC", Self.microphoneOff) }
      loggedMicrophoneDenied = true
      return refusePress("Microphone access is off. Enable Tok in System Settings.")
    }
    loggedMicrophoneDenied = false
    if !NetworkMonitor.shared.isOnline {
      Log.warn("NET", "No internet connection - dictation blocked.")
      return refusePress("No internet connection")
    }
    return true
  }

  private func cancelHoldTimers() {
    cancel(\.lockWorkItem, \.lockLimitWorkItem, \.sessionLimitWorkItem)
  }

  /// Nothing was recorded, so there is no row. The new generation disowns the readiness callback.
  private func abandonPendingCapture(showing event: EngineEvent) {
    capturePending = false
    captureGeneration &+= 1
    cancel(\.startingNoticeWorkItem)
    audioCapture.cancelPendingReadiness()
    emit(event)
    scheduleMicIdleRelease()
  }

  /// The hold was a system chord (Fn plus Delete): no sound, no error and no history row.
  private func handleChord() {
    guard !isStopping else { return }
    cancel(\.startingNoticeWorkItem)
    hotkeyManager?.resetToggle()
    if capturePending { return abandonPendingCapture(showing: .hidden) }
    guard captureActive, !turnLocked else { return }
    Log.info("HOTKEY", "Another key was pressed during the hold - capture abandoned.")
    discardCapture(record: false, announce: false)
  }

  /// Escape at any stage, or a second press once the turn is network-bound.
  private func handleCancel(source: String) {
    guard !isStopping else { return }
    if capturePending {
      hotkeyManager?.resetToggle()
      abandonPendingCapture(showing: .cancelled)
      Log.info("TURN", "Dictation cancelled before the microphone was ready (\(source)).")
    } else if captureActive {
      cancel(\.startingNoticeWorkItem)
      hotkeyManager?.resetToggle()
      Log.info("TURN", "Dictation cancelled during capture (\(source)).")
      discardCapture(record: true, announce: true)
    } else if isBusy {
      Log.info("TURN", "Cancel requested while finishing (\(source)).")
      onSession { $0.cancelTurn(source: source) }
    }
  }

  /// Ends the capture in flight without transcribing it: the live turn is abandoned uncommitted.
  func discardCapture(record: Bool, announce: Bool) {
    captureActive = false
    lastKeyUpTime = Self.now
    turnLocked = false
    let context = pendingTurn.finishing("cancel")
    cancelHoldTimers()
    cancel(\.pendingDuckItem)
    if config.duckAudio { AudioDucker.shared.restore() }
    emit(announce ? .cancelled : .hidden)
    // Set here for the reason handleKeyUp sets it: the drain must not overlap the next key-down.
    processingLock.withLock { isProcessing = true }
    onSession { engine in
      let capture = engine.audioCapture.stopRecording(
        gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0,
        silenceThresholdDb: context.configuration.trailSilenceDb)
      engine.turn = context
      engine.noteCaptureFinished(capture)
      context.liveClient?.abandonTurn()
      engine.onMain { $0.releaseOnDemandMicrophone() }
      if record { engine.recordCancelledTurn() }
      engine.releaseTurnAudio()
      engine.endBusy()
    }
  }

  private func beginCapture() {
    defer { if !captureActive { hotkeyManager?.resetToggle() } }
    func refuse(_ message: String) {
      emit(.failure(message))
      scheduleMicIdleRelease()
    }
    guard !isSecureInputActive(), NetworkMonitor.shared.isOnline else {
      return refuse("Dictation unavailable. Check input and connection.")
    }
    // A startup wait must not silently change the intended destination. A sink has none.
    let target = pendingTurn.target?.processIdentifier
    guard isHeadless || NSWorkspace.shared.frontmostApplication?.processIdentifier == target
    else { return refuse("Focus changed. Press again to dictate.") }
    correctionWatcher?.cancelPending()
    pendingTurn.liveClient?.startNewTurn(token: pendingTurn.turnToken)
    guard audioCapture.startRecording() else {
      pendingTurn.liveClient?.abandonTurn()
      return refuse("Microphone unavailable. Try again.")
    }
    captureActive = true
    pendingTurn = pendingTurn.capturing(
      at: Self.now, input: audioCapture.currentInput,
      prerollMsUsed: audioCapture.preRollMsUsedInTurn)
    if hot.soundFeedback { SoundManager.playStartSound() }
    emit(.listening(lockAfter: holdToLockInterval))
    emit(.captureStarted(pid: target, followFocus: hot.hudFollowFocus))
    prepareClipboard(for: pendingTurn.target)
    armHoldToLock()
    armSessionLimit()
    guard config.duckAudio else { return }
    arm(\.pendingDuckItem, after: 0.35) { engine in
      guard engine.captureActive else { return }
      AudioDucker.shared.duck(toFraction: Float(engine.config.duckFraction))
    }
  }

  /// Reads the clipboard while the user speaks, so the paste does not wait for it. A turn that may
  /// insert through Accessibility leaves it alone, as Settings promises, until the field declines.
  func prepareClipboard(for target: FrontmostApp?) {
    guard let target, config.restoreClipboard, !isHeadless, !insertsDirectly(into: target) else {
      return
    }
    if frontmostApps.current?.processIdentifier == target.processIdentifier { clipboard.prepare() }
  }

  private func handleKeyUp(finish: String = "release", eventTime: TimeInterval? = nil) {
    hotkeyManager?.resetToggle()
    let handlerTime = Self.now
    let keyUpTime = eventTime.flatMap { $0 > 0 && $0 <= handlerTime ? $0 : nil } ?? handlerTime
    if capturePending { return abandonPendingCapture(showing: .hidden) }
    guard captureActive, !turnLocked else { return }
    captureActive = false
    let context = pendingTurn.finishing(
      finish, releaseUptime: keyUpTime,
      keyUpEpoch: Date().timeIntervalSince1970 - (handlerTime - keyUpTime),
      eventQueueMs: (handlerTime - keyUpTime) * 1000)
    cancelHoldTimers()
    lastKeyUpTime = handlerTime
    // Busy from this instant: a re-press during the drain would reuse the buffers being finalized.
    processingLock.withLock { isProcessing = true }
    emitOnMain(.processing, forGeneration: context.turnID)
    onSession { $0.finalizeTurn(context) }
  }

  /// A normal release cancels this. Firing means the user is still holding, and can let go.
  private func armHoldToLock() {
    cancel(\.lockWorkItem)
    guard let lockAfter = holdToLockInterval else { return }
    arm(\.lockWorkItem, after: lockAfter) { engine in
      guard engine.captureActive, !engine.turnLocked else { return }
      engine.turnLocked = true
      Log.info("LOCK", "Turn locked after \(Self.fixed(lockAfter))s hold - press again to finish.")
      if engine.hot.soundFeedback {
        SoundManager.playLockSound(volumeScale: Self.cueVolume(engine.config))
      }
      engine.emit(.locked)
      // A locked turn nobody comes back to is an open microphone billing audio tokens.
      let limit = engine.config.lockLimitSec
      guard limit > 0 else { return }
      engine.arm(\.lockLimitWorkItem, after: limit) { engine in
        guard engine.turnLocked else { return }
        Log.warn("LOCK", "Locked turn reached LOCK_LIMIT (\(Self.fixed(limit))s).")
        engine.finishAtLimit("lock_limit")
      }
    }
  }

  /// Ends every turn before the live session limit and the REST request size, whichever is first.
  private func armSessionLimit() {
    let remaining = liveClient?.sessionRemainingSeconds ?? GeminiLiveClient.sessionLimitSeconds
    let limit =
      max(5.0, min(remaining, GeminiRestClient.maxInlineAudioSeconds) - Self.sessionLimitMargin)
    arm(\.sessionLimitWorkItem, after: limit) { engine in
      guard engine.captureActive else { return }
      Log.warn("LIMIT", "Maximum recording length reached after \(Self.fixed(limit, 0))s.")
      engine.finishAtLimit("session_limit")
    }
  }

  private func finishAtLimit(_ finish: String) {
    turnLocked = false
    handleKeyUp(finish: finish)
    if isBusy {
      emitOnMain(
        .processingStatus("Time limit reached, finishing"), forGeneration: captureGeneration)
    }
  }

  // MARK: - Finishing a capture (sessionQueue)

  /// Publishes the turn before the capture drains, so a cancel queued behind this finds it.
  func finalizeTurn(_ context: TurnContext) {
    guard !isStopping else { return }
    let startTime = Self.now
    turn = context
    evidence = TurnEvidence()
    (finalizing, cancelledWhileFinalizing) = (true, false)
    // A cancel before finishTurn must not mistake the last turn's result for this one's.
    (turnHasResult, turnCopyOnlyRequested) = (false, false)
    finalizeQueue.async { [weak self] in
      guard let self else { return }
      let capture = self.stopCapture(for: context)
      self.sessionQueue.async { self.finishTurn(capture, startTime: startTime) }
    }
  }

  func stopCapture(for context: TurnContext) -> CapturedAudio {
    let config = context.configuration
    return audioCapture.stopRecording(
      gracePeriodMs: config.postRollMs, minTrailMs: config.postRollMinMs,
      maxTrailMs: config.postRollMaxMs, silenceThresholdDb: config.trailSilenceDb,
      quietMarginDb: config.quietMarginDb)
  }

  /// Once per stopRecording call, before anything can build this turn's row.
  private func noteCaptureFinished(_ capture: CapturedAudio) {
    processingLock.withLock { lastCaptureEndUptime = Self.now }
    evidence = TurnEvidence(
      audioSeconds: capture.duration, peakDb: capture.peakDb, speechFrames: capture.speechFrames,
      onsetDb: audioCapture.onsetDbInTurn, finalize: capture.finalize)
  }

  /// Rejects a capture with nothing to transcribe, and starts the routes for the rest.
  func finishTurn(_ capture: CapturedAudio, startTime: TimeInterval) {
    let cancelled = cancelledWhileFinalizing
    (finalizing, cancelledWhileFinalizing) = (false, false)
    guard !isStopping else { return releaseTurnAudio() }
    let config = turn.configuration
    noteCaptureFinished(capture)
    // The cue waits for the recording to end, or the post-roll would capture it.
    if !cancelled, hot.soundFeedback, hot.releaseSound { playReleaseSound(Self.cueVolume(config)) }
    let isMicroClick = capture.duration < 0.15 || capture.capturedBytes <= 2000
    // A clip that was never measured (nil peak) counts as silent, so it stays on this Mac.
    let isSilentClip =
      capture.peakDb.map { $0 < Self.silentClipPeakDb } ?? true
      || capture.speechFrames <= Self.silentClipMaxSpeechFrames
    let hasSpeech = !cancelled && !capture.interrupted && !isMicroClick && !isSilentClip
    onMain { $0.releaseOnDemandMicrophone(holdAfterSpeech: hasSpeech) }
    if config.duckAudio {
      onMain { $0.cancel(\.pendingDuckItem) }
      AudioDucker.shared.restore()
    }
    evidence.captureFinalizeMs = Self.ms(since: startTime)

    if cancelled {
      recordCancelledTurn()
      releaseTurnAudio()
      endBusy()
    } else if capture.interrupted {
      currentTurnId &+= 1
      turnSettled = false
      settle(
        turnId: currentTurnId, route: "microphone",
        outcome: .failure(
          Self.error("Tok.Microphone", 1, "Microphone interrupted. Nothing pasted. Try again.")))
    } else if isMicroClick {
      Log.warn("INPUT", "Ignored short click (\(Self.fixed(capture.duration * 1000, 0))ms).")
      rejectTurn(showing: .hidden)
    } else if isSilentClip {
      let peak = capture.peakDb.map { String(format: "%.1f dBFS", $0) } ?? "not measured"
      Log.warn("INPUT", "No speech in clip: peak \(peak), \(capture.speechFrames) speech frames.")
      noteNoSpeechTurn()
      recordTurn(makeRecord("empty", race: false))
      rejectTurn(showing: .failure(Self.noSpeechMessage))
    } else {
      startRoutes(capture)
    }
  }

  private func rejectTurn(showing event: EngineEvent) {
    let generation = turn.turnID
    turn.liveClient?.abandonTurn()
    releaseTurnAudio()
    processingLock.withLock { isProcessing = false }
    scheduleRejectedTurnUI { [weak self] in
      guard let self else { return }
      if self.captureGeneration == generation { self.emit(event) }
      self.scheduleMicIdleRelease()
    }
  }

  private func startRoutes(_ capture: CapturedAudio) {
    let config = turn.configuration
    currentTurnId += 1
    let turnId = currentTurnId
    (turnSettled, wsCommitInFlight, wsTerminal, restTerminal) = (false, false, false, false)
    (restReturnedEmpty, restResent) = (false, false)
    (turnHasResult, turnCopyOnlyRequested) = (false, false)
    (lastRestError, restAttemptStart, turnRestAudio, preparedTarget) = (nil, nil, nil, nil)
    turnPCM = capture.pcmData
    let remaining = TurnDeadline.remaining(
      budget: TurnDeadline.budget(fallbackTimeout: config.restFallbackTimeout),
      elapsed: Self.now - turn.releaseUptime)
    arm(\.pendingTurnDeadline, after: remaining, on: sessionQueue) {
      $0.settleAtDeadline(turnId: turnId, duration: capture.duration)
    }
    arm(\.pendingProgressNotice, after: 1.5, on: sessionQueue) { engine in
      if engine.isOpen(turnId) {
        engine.emitOnMain(.processingStatus("Still working"), forGeneration: engine.turn.turnID)
      }
    }
    let size = "\(capture.chunkCount) chunks, \(capture.pcmData.count / 1024) KB"
    Log.info(
      "AUDIO", "Captured \(Self.fixed(capture.duration, 2))s audio (\(size)). Committing turn...")
    if config.enableLiveWebSocket, let client = turn.liveClient, client.canCommitTurn {
      commitLiveTurn(turnId, client: client)
    } else {
      // Exclusive REST must discard queued audio before a late live handshake.
      turn.liveClient?.abandonTurn()
      executeRestFallback(
        turnId: turnId,
        reason: config.enableLiveWebSocket
          ? "Live connection not ready or recording incomplete"
          : "Live WebSockets Disabled in EngineConfiguration")
    }
    inspectTarget(turnId: turnId)
  }

  // MARK: - The route race (sessionQueue)

  private func isOpen(_ turnId: UInt64) -> Bool { currentTurnId == turnId && !turnSettled }

  private func commitLiveTurn(_ turnId: UInt64, client: GeminiLiveClient) {
    let start = Self.now
    let timeout = max(0.1, turn.configuration.restFallbackTimeout)
    arm(\.pendingFallbackTimer, after: timeout, on: sessionQueue) { engine in
      guard engine.isOpen(turnId) else { return }
      let reason = "WebSocket Settlement Timeout (> \(Self.fixed(timeout))s)"
      Log.warn("WS", "\(reason); executing REST fallback (hedge - WS may still land first)...")
      engine.executeRestFallback(turnId: turnId, reason: reason, backupRoute: true)
    }
    wsCommitInFlight = true
    // Read before the commit, which can itself produce the first text.
    let liveIsSilent = (evidence.audioSeconds ?? 0) >= 2.0 && !client.hasReceivedTokens
    client.commitTurn { [weak self] result in
      self?.onSession { engine in
        guard engine.isOpen(turnId) else { return }
        switch result {
        case .success(let payload):
          let usage = client.lastTurnUsage
          engine.noteLiveSettlement(client)
          engine.settle(
            turnId: turnId, route: "WS",
            outcome: engine.transcript(
              payload.text, isLiveRoute: true, firstTokenMs: payload.firstTokenMs, start: start,
              inputTokens: usage?.inputTokens, outputTokens: usage?.outputTokens))
        case .failure(let error):
          engine.handleLiveFailure(turnId: turnId, error: error, client: client)
        }
      }
    }
    // Two seconds with no interim text: start REST now, after the commit so it delays nothing.
    guard liveIsSilent else { return }
    cancel(\.pendingFallbackTimer)
    let reason = "No live interim during hold (hedge)"
    Log.warn("WS", "\(reason); executing REST fallback in parallel...")
    executeRestFallback(turnId: turnId, reason: reason, backupRoute: true)
  }

  private func noteLiveSettlement(_ client: GeminiLiveClient) {
    evidence.settlePath = client.lastSettlePath
    evidence.firstInterimMs = client.lastTurnFirstInterimMs
  }

  private func transcript(
    _ text: String, isLiveRoute: Bool, firstTokenMs: Double = 0, start: TimeInterval,
    fallbackReason: String? = nil, inputTokens: Int?, outputTokens: Int?
  ) -> TurnOutcome {
    let config = turn.configuration
    return .success(
      text: text,
      transport: isLiveRoute
        ? "Live WebSocket (\(config.geminiLiveModel))" : "REST API (\(config.geminiModel))",
      firstTokenMs: firstTokenMs, roundtripMs: Self.ms(since: start),
      audioDuration: evidence.audioSeconds ?? 0, keyUpTime: turn.releaseUptime,
      captureFinalizeMs: evidence.captureFinalizeMs, fallbackReason: fallbackReason,
      isLiveRoute: isLiveRoute, inputTokens: inputTokens, outputTokens: outputTokens)
  }

  private func handleLiveFailure(turnId: UInt64, error: Error, client: GeminiLiveClient) {
    let duration = evidence.audioSeconds ?? 0
    let (domain, code) = ((error as NSError).domain, (error as NSError).code)
    wsTerminal = true
    // REST already ended and was kept waiting for this result, so no route is left.
    if restTerminal {
      client.abandonTurn()
      // An empty REST answer earns a second request only when the live route broke.
      if restReturnedEmpty, !(domain == "Tok" && code == -2),
        shouldResendEmptyRest(duration: duration)
      {
        return executeRestFallback(
          turnId: turnId, reason: "Empty backup transcript after a live failure", isRetry: true,
          backupRoute: true)
      }
      return settle(
        turnId: turnId, route: "WS",
        outcome: restReturnedEmpty ? .empty(audioDuration: duration) : .failure(error))
    }
    guard pendingFallbackTimer != nil else {
      return Log.debug("SESSION", "WS failed for turn #\(turnId); hedge REST already in flight.")
    }
    // Code -2 is not a transport failure: the model processed the whole clip and heard nothing.
    let speechFrames = evidence.speechFrames ?? 0
    if domain == "Tok", code == -2, speechFrames < Self.wsNoSpeechTrustFrames {
      Log.warn("WS", "No speech recognized (\(speechFrames) speech frames); REST suppressed.")
      noteLiveSettlement(client)
      return settle(turnId: turnId, route: "WS", outcome: .empty(audioDuration: duration))
    }
    cancel(\.pendingFallbackTimer)
    let reason = "WebSocket Disconnected / Error (\(error.localizedDescription))"
    Log.warn("WS", "\(reason). Falling back to REST...")
    executeRestFallback(turnId: turnId, reason: reason, backupRoute: true)
  }

  /// Races the live route: the first result to reach settle() wins. `isRetry` is the one re-send
  /// after an empty transcript. `backupRoute` stands in for a live route that stalled or failed.
  private func executeRestFallback(
    turnId: UInt64, reason: String, isRetry: Bool = false, backupRoute: Bool = false
  ) {
    guard isOpen(turnId) else { return }
    if backupRoute { evidence.hedgeFired = true }
    if backupRoute, !isRetry {
      emitOnMain(.processingStatus("Using backup route"), forGeneration: turn.turnID)
    }
    if isRetry { (restResent, restTerminal, restReturnedEmpty) = (true, false, false) }
    let start = restAttemptStart ?? Self.now
    restAttemptStart = start
    let (pcm, encoded) = (turnPCM ?? Data(), turnRestAudio)
    let injectedTranscribe = restTranscribe
    let configuration = turn.configuration
    // Exists before restQueue starts, so a cancel that lands first keeps the audio on this Mac.
    let gate = CancellableRequest()
    pendingRestRequest = gate
    restQueue.async { [weak self] in
      guard !gate.isCancelled else { return }
      let audio = encoded ?? Self.encodeForRest(pcm)
      self?.onSession { if $0.isOpen(turnId) { $0.turnRestAudio = audio } }
      guard !gate.isCancelled else { return }
      let completion: (RestResult) -> Void = { result in
        self?.onSession {
          $0.handleRestResult(
            result, turnId: turnId, start: start, reason: reason, backupRoute: backupRoute)
        }
      }
      let request: CancellableRequest
      if let injectedTranscribe {
        request = injectedTranscribe(audio, completion)
        gate.attach(request)
      } else {
        request = Self.restCall(configuration, scope: gate)(audio, completion)
      }
      guard let self else { return request.cancel() }
      self.sessionQueue.async {
        // Every cancel runs on this queue and reached the gate, or will reach the request.
        if !gate.isCancelled, self.pendingRestRequest === gate {
          self.pendingRestRequest = request
        } else {
          request.cancel()
        }
      }
    }
  }

  private static func restCall(_ config: EngineConfiguration, scope: CancellableRequest)
    -> RestTranscribe
  {
    { audio, completion in
      GeminiRestClient.transcribe(
        audio: audio, apiKey: config.geminiApiKey, model: config.geminiModel,
        languageCodes: config.languageCodes, customVocabulary: config.recognitionVocabulary,
        smartTranscription: config.smartTranscription, scope: scope, completion: completion)
    }
  }

  private static func encodeForRest(_ pcm: Data) -> RestAudio {
    let start = now
    let audio = RestAudioEncoder.encode(pcm: pcm)
    let sizes = "\(audio.data.count / 1024) KB from \(pcm.count / 1024) KB PCM"
    Log.info("REST", "payload \(audio.mimeType) \(sizes), encode \(fixed(ms(since: start)))ms")
    return audio
  }

  private func handleRestResult(
    _ result: RestResult, turnId: UInt64, start: TimeInterval, reason: String, backupRoute: Bool
  ) {
    guard isOpen(turnId) else { return }
    let answer: RestAnswer
    switch result {
    case .failure(let error): return handleRestFailure(turnId: turnId, error: error)
    case .success(let payload): answer = payload
    }
    if answer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let duration = evidence.audioSeconds ?? 0
      (restTerminal, restReturnedEmpty) = (true, true)
      if wsRouteViable {
        return Log.warn("REST", "Empty transcript; waiting for the live result.")
      }
      if shouldResendEmptyRest(duration: duration) {
        Log.warn(
          "REST", "Empty transcript for \(Self.fixed(duration))s of audio - re-sending once.")
        return executeRestFallback(
          turnId: turnId, reason: reason, isRetry: true, backupRoute: backupRoute)
      }
    }
    settle(
      turnId: turnId, route: "REST",
      outcome: transcript(
        answer.text, isLiveRoute: false, start: start, fallbackReason: reason,
        inputTokens: answer.inputTokens, outputTokens: answer.outputTokens))
  }

  /// A general model sometimes returns nothing for real speech. A transcription model does not.
  private func shouldResendEmptyRest(duration: Double) -> Bool {
    duration >= 0.6 && !restResent
      && !ModelCapabilities.isDedicatedSTT(turn.configuration.geminiModel)
  }

  /// A hedge that fails while the live commit is in flight leaves the turn open.
  func handleRestFailure(turnId: UInt64, error: Error) {
    guard isOpen(turnId) else { return }
    restTerminal = true
    lastRestError = error
    guard Self.shouldSettleOnRestFailure(wsViable: wsRouteViable) else {
      return Log.warn("REST", "Waiting for the live result: \(error.localizedDescription)")
    }
    settle(turnId: turnId, route: "REST", outcome: .failure(error))
  }

  var wsRouteViable: Bool {
    turn.configuration.enableLiveWebSocket && turn.liveClient != nil && wsCommitInFlight
      && !wsTerminal
  }

  static func shouldSettleOnRestFailure(wsViable: Bool) -> Bool { !wsViable }

  /// An empty REST answer or a recorded REST error says more than "deadline exceeded".
  func settleAtDeadline(turnId: UInt64, duration: Double) {
    let error =
      lastRestError
      ?? Self.error(
        NSURLErrorDomain, NSURLErrorTimedOut, "Dictation deadline exceeded; nothing pasted.")
    settle(
      turnId: turnId, route: "deadline",
      outcome: restReturnedEmpty && lastRestError == nil
        ? .empty(audioDuration: duration) : .failure(error))
  }

  /// Makes every route stale, so none reaches settle(): a cancel neither pastes nor fails.
  func cancelTurn(source: String) {
    guard !isStopping, isBusy else { return }
    // The words arrived. A second press means "next phrase": paste. Escape means "not here": copy.
    if turnHasResult {
      if source == "escape" { turnCopyOnlyRequested = true }
      return Log.info("TURN", "Cancel (\(source)) arrived after the transcript.")
    }
    // The draining capture owns the recording, so finishTurn writes the row and clears busy.
    if finalizing {
      guard !cancelledWhileFinalizing else { return }
      cancelledWhileFinalizing = true
      audioCapture.cancelTrailingCapture()
      turn.liveClient?.abandonTurn()
      return emitOnMain(.cancelled, forGeneration: turn.turnID)
    }
    let generation = turn.turnID
    retireTurn()
    (wsCommitInFlight, wsTerminal, restTerminal) = (false, true, true)
    turn.liveClient?.abandonTurn()
    recordCancelledTurn()
    releaseTurnAudio()
    endBusy { engine in
      if engine.captureGeneration == generation { engine.emit(.cancelled) }
      // A cancelled turn earns no warm hold, even when its capture already armed one.
      engine.releaseOnDemandMicrophone()
    }
  }

  private func retireTurn() {
    currentTurnId &+= 1
    turnSettled = true
    cancelTurnTimers()
    postProcessingStage.cancel()
  }

  private func cancelTurnTimers() {
    cancel(\.pendingTurnDeadline, \.pendingFallbackTimer, \.pendingProgressNotice)
    pendingRestRequest?.cancel()
    pendingRestRequest = nil
  }

  /// Always before isProcessing clears: after that a new capture may own the buffer.
  private func releaseTurnAudio() {
    (turnRestAudio, turnPCM) = (nil, nil)
    audioCapture.releaseRecordedAudio()
  }

  /// The sole place a turn's result reaches delivery or the error path. A late result is dropped.
  func settle(turnId: UInt64, route: String, outcome: TurnOutcome) {
    guard !isStopping else { return }
    guard isOpen(turnId) else {
      return Log.debug("SESSION", "Stale result for turn #\(turnId) ignored (\(route))")
    }
    turnSettled = true
    // Read before abandonTurn, which can itself rotate the socket.
    evidence.reconnectedDuringTurn = turn.liveClient?.lastConnectionChangedDuringTurn
    evidence.roundTrip = turn.liveClient?.lastRoundTrip
    evidence.hedgeWinner = evidence.hedgeFired ? ["WS": "ws", "REST": "rest"][route] : nil
    cancelTurnTimers()
    if route != "WS" { turn.liveClient?.abandonTurn() }
    releaseTurnAudio()

    switch outcome {
    case .transcript(let transcript):
      consecutiveNoSpeechTurns = 0
      turnHasResult = true
      postProcessingStage.process(
        text: transcript.text, configuration: turn.configuration, appName: turn.target?.name,
        appBundleId: turn.target?.bundleIdentifier
      ) { [weak self] processed in
        guard let self, !self.isStopping, turnId == self.currentTurnId else { return }
        var result = transcript
        (result.text, result.postProcessing) = (processed.text, processed.metrics)
        self.deliver(result)
      }
    case .empty(let audioDuration):
      noteNoSpeechTurn()
      finishUndelivered("empty", route: route, showing: Self.noSpeechMessage, audioDuration)
    case .failure(let error):
      let tag = route == "microphone" ? "MIC" : "TRANSCRIBE"
      Log.error(tag, "Turn failed: \(error.localizedDescription)")
      if hot.soundFeedback { SoundManager.playErrorSound() }
      finishUndelivered(
        "error", route: route, showing: Self.hudMessage(for: error), nil,
        error: error.localizedDescription)
    }
  }

  private func finishUndelivered(
    _ outcome: String, route: String, showing message: String, _ audioSeconds: Double?,
    error: String? = nil
  ) {
    emitOnMain(.failure(message), forGeneration: turn.turnID)
    var record = makeRecord(outcome)
    (record.transport, record.audioSeconds, record.error) = (route, audioSeconds, error)
    record.totalMs = Self.ms(since: turn.releaseUptime)
    recordTurn(record)
    endBusy()
  }

  /// Three silent turns with the permission missing is a revoked permission, not a quiet room.
  private func noteNoSpeechTurn() {
    consecutiveNoSpeechTurns += 1
    guard consecutiveNoSpeechTurns == 3 else { return }
    guard AVCaptureDevice.authorizationStatus(for: .audio) != .authorized else {
      return Log.warn("MIC", "3 consecutive no-speech turns - check the selected input device.")
    }
    Log.error("MIC", Self.microphoneOff)
    emitOnMain(
      .failure("Microphone access lost. Check System Settings."), forGeneration: turn.turnID)
  }

  private static func hudMessage(for error: Error) -> String {
    let ns = error as NSError
    switch (ns.domain, ns.code) {
    case ("Tok.Microphone", _): return "Microphone interrupted. Try again."
    // RESTResponse constructs these descriptions without remote response text.
    case ("GeminiAPI", _): return ns.localizedDescription
    case (NSURLErrorDomain, NSURLErrorNotConnectedToInternet),
      (NSURLErrorDomain, NSURLErrorNetworkConnectionLost),
      (NSURLErrorDomain, NSURLErrorDataNotAllowed):
      return "No internet connection. Nothing pasted."
    case (NSURLErrorDomain, NSURLErrorTimedOut): return "Network timeout. Nothing pasted."
    case (NSURLErrorDomain, NSURLErrorCannotFindHost),
      (NSURLErrorDomain, NSURLErrorCannotConnectToHost),
      (NSURLErrorDomain, NSURLErrorDNSLookupFailed):
      return "Can't reach Gemini. Nothing pasted."
    case (NSURLErrorDomain, NSURLErrorSecureConnectionFailed):
      return "Secure connection failed. Nothing pasted."
    default: return "Transcription failed. Nothing pasted."
    }
  }

  // MARK: - Delivery (sessionQueue)

  private var mayDeliver: Bool {
    !isStopping && !isSecureInputActive() && isAccessibilityTrusted()
  }

  private func insertsDirectly(into target: FrontmostApp?) -> Bool {
    hot.axInjectionEnabled && !isHeadless
      && !AXTextInjector.isExcluded(bundleID: target?.bundleIdentifier)
  }

  /// Looks at the destination field during the network round trip. Never touches the clipboard.
  private func inspectTarget(turnId: UInt64) {
    guard let target = turn.target, insertsDirectly(into: target), mayDeliver,
      frontmostApps.current?.processIdentifier == target.processIdentifier
    else { return }
    let injector = directInjector
    probeQueue.async { [weak self] in
      let prepared = injector.prepareTarget(
        targetPID: target.processIdentifier, bundleID: target.bundleIdentifier)
      self?.onSession { if $0.currentTurnId == turnId { $0.preparedTarget = prepared } }
    }
  }

  private func deliver(_ result: TurnTranscript) {
    guard !isStopping else { return }
    let config = turn.configuration
    let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      Log.warn("AI", "Received empty transcription from Gemini.")
      emitOnMain(.failure(Self.noSpeechMessage), forGeneration: turn.turnID)
      recordTurn(makeRecord("empty", result: result))
      return endBusy()
    }
    guard
      let text = try? ReplacementEngine.apply(trimmed, compiled: config.compiledReplacementRules)
    else {
      Log.warn("VOCAB", "Replacement budget exceeded; no text was pasted.")
      let outcome =
        config.historyEnabled
        ? "Original text saved in History." : "Nothing pasted. Review Vocabulary."
      let error = "Vocabulary replacements exceeded safe limits. \(outcome)"
      return finishDelivery(trimmed, result: result, report: DeliveryReport(error: error))
    }
    send(text, of: result)
  }

  private func copyOnlyReason(targetPID: pid_t?) -> CopyReason? {
    if isSecureInputActive() { return .secureInput }
    if turnCopyOnlyRequested { return .cancelled }
    if !isAccessibilityTrusted() { return .accessibilityRevoked }
    guard let targetPID, targetPID > 0,
      frontmostApps.verifiedProcessIdentifier(expected: targetPID) != nil
    else { return .focusChanged }
    return nil
  }

  private func send(_ text: String, of result: TurnTranscript) {
    guard !isStopping else { return }
    let config = turn.configuration
    let start = Self.now
    if case .sink(let deliver) = delivery {
      deliver(config.trailingSpace ? text + " " : text)
      return finishDelivery(
        text, result: result,
        report: DeliveryReport(injected: true, latencyMs: Self.ms(since: start)))
    }
    guard insertsDirectly(into: turn.target) else {
      return sendViaClipboard(text, of: result)
    }
    let pid = turn.target?.processIdentifier
    if let reason = copyOnlyReason(targetPID: pid) {
      return sendViaClipboard(text, of: result, copyReason: reason)
    }
    // Helper-hosted fields can accept an ordinary paste. A field switch during
    // the insertion itself must remain copy-only, even if focus later returns.
    guard let targetPID = pid, frontmostApps.ownsFocusedElement(targetPID) else {
      return sendViaClipboard(text, of: result, declinedInsertMs: Self.ms(since: start))
    }
    let report: DeliveryReport
    let outcome = directInjector.inject(
      text: TextInjector.payload(for: text, appendSpace: config.trailingSpace) ?? "",
      targetPID: targetPID, bundleID: turn.target?.bundleIdentifier, prepared: preparedTarget)
    let insertMs = Self.ms(since: start)
    switch outcome {
    case .inserted:
      report = DeliveryReport(injected: true, latencyMs: insertMs)
      Log.debug("INJECT", "Text inserted through Accessibility; clipboard not used.")
      if hot.soundFeedback { SoundManager.playCommitSound() }
    case .indeterminate(let reason):
      // The app may already have the text, so a paste here could put it in twice.
      Log.warn("INJECT", "Insertion not confirmed (\(reason.rawValue)); not pasting a copy.")
      return finishDelivery(
        text, result: result,
        report: DeliveryReport(
          latencyMs: insertMs,
          error: config.historyEnabled
            ? "Text may be missing. Check the app before you paste. Text saved in history."
            : "Text may be missing. Check the app before you dictate it again.",
          unconfirmed: true))
    case .fallback(.targetMismatch):
      return sendViaClipboard(
        text, of: result, declinedInsertMs: insertMs, copyReason: .focusChanged)
    case .fallback(.roleNotEditable):
      return sendViaClipboard(
        text, of: result, declinedInsertMs: insertMs, copyReason: .secureInput)
    case .fallback(let reason):
      Log.debug("INJECT", "Accessibility declined the text (\(reason.label)).")
      return sendViaClipboard(text, of: result, declinedInsertMs: insertMs)
    }
    armCorrections(text, targetPID: targetPID)
    finishDelivery(text, result: result, report: report)
  }

  // Every clipboard write, including a manual copy after an AX refusal, must
  // preserve an unrestorable item. A cached snapshot stays on sessionQueue.
  private func sendViaClipboard(
    _ text: String, of result: TurnTranscript, clipboardReadiness: ClipboardReadiness? = nil,
    declinedInsertMs: Double = 0, copyReason: CopyReason? = nil
  ) {
    guard !isStopping else { return }
    let config = turn.configuration
    var readiness = clipboardReadiness
    if config.restoreClipboard, readiness == nil {
      if hasReadySnapshot() {
        readiness = .ready
      } else {
        let turnId = currentTurnId
        clipboard.awaitPrepared { [weak self] ready in
          self?.onSession { engine in
            guard engine.currentTurnId == turnId else { return }
            engine.sendViaClipboard(
              text, of: result, clipboardReadiness: ready, declinedInsertMs: declinedInsertMs,
              copyReason: copyReason)
          }
        }
        return
      }
    }
    var report: DeliveryReport
    let pid = turn.target?.processIdentifier
    if let readiness, readiness != .ready {
      report = DeliveryReport(error: clipboardError(readiness))
    } else if let reason = copyReason ?? copyOnlyReason(targetPID: pid) {
      let copy = clipboard.copyOnly(text, config.restoreClipboard, config.trailingSpace) {
        self.isStopping ? .cancel : .copy
      }
      report = DeliveryReport(latencyMs: copy.latencyMs)
      switch copy.outcome {
      case .copied: report.copied = reason
      case .clipboardUnavailable:
        report.error = config.restoreClipboard ? clipboardError(.timedOut) : clipboardChangedError()
      default: report.error = "Clipboard write failed. Text not copied."
      }
    } else if let pid {
      report = paste(text, targetPID: pid)
      if report.injected { armCorrections(text, targetPID: pid) }
    } else {
      report = DeliveryReport(error: "Destination unavailable. Nothing pasted.")
    }
    report.latencyMs += declinedInsertMs
    finishDelivery(text, result: result, report: report)
  }

  private func clipboardError(_ readiness: ClipboardReadiness) -> String {
    let reason = readiness == .timedOut ? "Clipboard busy." : "Clipboard item can’t be restored."
    return reason
      + (turn.configuration.historyEnabled ? " Text saved in history." : " Nothing pasted.")
  }

  private func clipboardChangedError() -> String {
    "Clipboard changed."
      + (turn.configuration.historyEnabled ? " Text saved in history." : " Nothing pasted.")
  }

  private func armCorrections(_ text: String, targetPID: pid_t) {
    guard turn.configuration.learnCorrections else { return }
    let appName = turn.target?.name ?? Self.appName(targetPID) ?? ""
    onMain { $0.correctionWatcher?.arm(pastedText: text, targetPid: targetPID, appName: appName) }
  }

  private func paste(_ text: String, targetPID: pid_t) -> DeliveryReport {
    let config = turn.configuration
    let result = clipboard.paste(
      text, config.restoreClipboard, hot.soundFeedback, config.trailingSpace,
      {
        if self.isStopping { return .cancel }
        // Permissions may change during the live focus round trip.
        let verified =
          self.mayDeliver
          && self.frontmostApps.verifiedProcessIdentifier(expected: targetPID) != nil
        if self.isStopping { return .cancel }
        return verified && self.mayDeliver ? .paste : .copy
      })
    var report = DeliveryReport(latencyMs: result.latencyMs)
    switch result.outcome {
    case .dispatched: report.injected = true
    case .copied:
      report.copied =
        isSecureInputActive()
        ? .secureInput
        : !isAccessibilityTrusted() ? .accessibilityRevoked : .focusChanged
    case .clipboardUnavailable:
      report.error = config.restoreClipboard ? clipboardError(.timedOut) : clipboardChangedError()
    case .dispatchCancelled: report.error = "Dictation stopped. Text not copied."
    case .failed: report.error = "Paste failed. Text not pasted."
    }
    return report
  }

  private func finishDelivery(_ text: String, result: TurnTranscript, report: DeliveryReport) {
    if report.copied != nil, report.error == nil, hot.soundFeedback {
      SoundManager.playCommitSound()
    }
    let totalMs = Self.ms(since: result.keyUpTime)
    let generation = turn.turnID
    let problem = report.error ?? report.copied?.rawValue
    onMain { engine in
      guard engine.captureGeneration == generation else { return }
      engine.emit(problem.map { .failure($0) } ?? .success(text))
    }
    // Estimate without counts: 25 tokens per audio second plus 1 s of padding, 4 characters a token.
    let cost = turn.settings.transcriptionCostUSD(
      inputTokens: result.inputTokens ?? Int((result.audioDuration + 1.0) * 25.0),
      outputTokens: result.outputTokens ?? max(1, text.count / 4), isLiveRoute: result.isLiveRoute)
    let cleanup = result.postProcessing
    var record = makeRecord(report.error == nil ? "success" : "delivery_failed", result: result)
    (record.text, record.charCount) = (text, text.count)
    record.wordCount = WordTokenizer.count(in: text)
    (record.injectMs, record.totalMs, record.injected) = (
      report.latencyMs, totalMs, report.injected
    )
    (record.deliveryOutcome, record.error) = (report.outcome, report.error)
    (record.inputTokens, record.outputTokens) = (result.inputTokens, result.outputTokens)
    record.tokensMetered = result.inputTokens != nil && result.outputTokens != nil
    record.transcriptionCostUSD = cost
    record.costUSD = cleanup.costUSD.map { cost + $0 }
    record.postProcessing = cleanup
    if cleanup.status != "off" {
      let completed = cleanup.status == "completed"
      let message =
        "status=\(cleanup.status) code=\(cleanup.errorCode ?? "none") original_used=\(!completed)"
      if completed { Log.debug("CLEANUP", message) } else { Log.warn("CLEANUP", message) }
    }
    let readyMs = Self.ms(since: result.keyUpTime)
    record.readyMs = readyMs
    recordTurn(record)
    endBusy()
    Log.debug("LATENCY", "Key-up to next-turn readiness: \(Self.fixed(readyMs))ms")
  }

  // MARK: - Rows

  private func makeRecord(
    _ outcome: String, levels: Bool = true, race: Bool = true, result: TurnTranscript? = nil
  ) -> TurnRecord {
    TurnRecord.make(
      outcome, turn: turn, evidence: evidence, levels: levels, race: race, result: result)
  }

  private func recordTurn(_ record: TurnRecord) {
    history?.record(record, token: turn.turnToken, prices: turn.settings)
    emit(.turnSettled(record))
  }

  private func recordCancelledTurn() {
    var record = makeRecord("cancelled", levels: false, race: false)
    record.finishMode = "cancel"
    recordTurn(record)
  }

  // MARK: - Helpers

  private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
  private static func ms(since start: TimeInterval) -> Double { (now - start) * 1000 }
  private static func fixed(_ value: Double, _ digits: Int = 1) -> String {
    String(format: "%.\(digits)f", value)
  }
  private static let microphoneOff =
    "Microphone access is off. Enable Tok in System Settings > Privacy & Security > Microphone."
  private static var secureInputHolder: String { SecureInputMonitor.holderName() ?? "another app" }
  private static func appName(_ pid: pid_t) -> String? {
    NSRunningApplication(processIdentifier: pid)?.localizedName
  }
  private static func error(_ domain: String, _ code: Int, _ message: String) -> NSError {
    NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private static func cueVolume(_ config: EngineConfiguration) -> Float {
    AudioDucker.shared.isDucked ? Float(1.0 / max(0.15, config.duckFraction)) : 1.0
  }

  /// sessionQueue. The last step of a turn: a new capture may start from here on.
  private func endBusy(_ notice: @escaping (DictationEngine) -> Void = { _ in }) {
    processingLock.withLock { isProcessing = false }
    onMain {
      notice($0)
      $0.scheduleMicIdleRelease()
    }
  }

  private func emit(_ event: EngineEvent) { delegate?.engineDidEmit(event) }
  private func emitOnMain(_ event: EngineEvent) { onMain { $0.emit(event) } }
  private func emitOnMain(_ event: EngineEvent, forGeneration generation: UInt64) {
    onMain { engine in
      guard engine.captureGeneration == generation else { return }
      engine.emit(event)
    }
  }
  private func onMain(_ work: @escaping (DictationEngine) -> Void) {
    DispatchQueue.main.async { [weak self] in if let self { work(self) } }
  }
  private func onSession(_ work: @escaping (DictationEngine) -> Void) {
    sessionQueue.async { [weak self] in if let self { work(self) } }
  }

  /// Replaces the one-shot timer in `slot`. Each slot is armed, cancelled and fired on one queue.
  private func arm(
    _ slot: Timer, after seconds: TimeInterval, on queue: DispatchQueue = .main,
    _ work: @escaping (DictationEngine) -> Void
  ) {
    self[keyPath: slot]?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self[keyPath: slot] = nil
      work(self)
    }
    self[keyPath: slot] = item
    queue.asyncAfter(deadline: .now() + seconds, execute: item)
  }

  private func cancel(_ slots: Timer...) {
    for slot in slots {
      self[keyPath: slot]?.cancel()
      self[keyPath: slot] = nil
    }
  }
}
