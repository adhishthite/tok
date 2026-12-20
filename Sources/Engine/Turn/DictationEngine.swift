// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import AppKit
import AudioToolbox
import Carbon
import CoreAudio
import Foundation
import IOKit
import Network
import SQLite3

// MARK: - Orchestrator (Core State Machine)

public final class DictationEngine {
  // Main-thread-only gate for the setup shortcut test.
  public var acceptsNewCaptures = true
  private var stopping = false
  private var isStopping: Bool {
    processingLock.lock()
    defer { processingLock.unlock() }
    return stopping
  }
  private let feedback = EngineFeedback()
  public weak var delegate: DictationEngineDelegate? {
    didSet {
      feedback.delegate = delegate
      Log.configure(
        delegate: delegate, apiKey: config.geminiApiKey, privacyMode: config.privacyMode)
    }
  }
  // The configuration, live client and history store a live settings change replaces together,
  // between turns. Read from main, the capture queue and sessionQueue: always copy it out under
  // the lock, then act on the copy. A turn never looks here; it carries its own TurnContext.
  private let liveClientLock = NSLock()
  private var liveRoute: LiveRoute
  private var currentRoute: LiveRoute {
    liveClientLock.lock()
    defer { liveClientLock.unlock() }
    return liveRoute
  }
  var config: EngineConfiguration { currentRoute.configuration }
  var liveClient: GeminiLiveClient? { currentRoute.client }
  var history: HistoryStore? { currentRoute.history }
  /// Builds the client for a configuration, or nil when the live route is off. Replaceable so a
  /// test can swap clients that never open a connection.
  var makeLiveClient: (EngineConfiguration) -> GeminiLiveClient? = DictationEngine.liveClient(for:)
  // Main-thread-only. A live settings change that arrived during a turn, applied when it ends.
  private var pendingLiveConfiguration: EngineConfiguration?
  // Main-thread-only: the capture pipeline is running, so a replacement client should connect.
  var pipelineStarted = false
  // Fixed at init, so every queue reads it without synchronization.
  let delivery: Delivery
  private var isHeadless: Bool {
    if case .sink = delivery { return true }
    return false
  }
  // Settings that DictationStore swaps in without an engine restart (audit F30). The
  // struct is replaced whole under hotLock and read as a snapshot on whichever queue
  // needs it, so a mid-turn change applies from the next read without a data race.
  private let hotLock = NSLock()
  private var hotSettings: HotSettings
  var hot: HotSettings {
    hotLock.lock()
    defer { hotLock.unlock() }
    return hotSettings
  }
  let audioCapture: AudioCaptureEngine
  private var hotkeyManager: HotkeyManager?
  /// Replaceable so a test can say which app is in front.
  var frontmostApps = FrontmostAppCache()
  // How a settled transcript reaches the destination. Replaceable so a test can answer for the
  // system and for both routes; nothing else assigns them.
  var clipboard = ClipboardDelivery()
  var isSecureInputActive: () -> Bool = { SecureInputMonitor.isActive }
  var isAccessibilityTrusted: () -> Bool = { AXIsProcessTrusted() }
  /// sessionQueue-only. It asks which process is in front when it starts and again right before
  /// it writes, and gets no answer once the turn may no longer deliver.
  lazy var directInjector = AXTextInjector(
    provider: SystemAXProvider(currentPID: { [weak self] in
      guard let self, self.mayDeliver else { return nil }
      return self.frontmostApps.verifiedDirectInsertionPID()
    }))
  private var correctionWatcher: CorrectionWatcher?

  // Cross-thread "is a turn active" flag: set on main at key-up, cleared on sessionQueue when
  // the turn ends, read by handleKeyDown on main, which must never wait for sessionQueue.
  var isProcessing: Bool = false
  let processingLock = NSLock()
  private var isBusy: Bool {
    processingLock.lock()
    defer { processingLock.unlock() }
    return isProcessing
  }
  // Guarded by processingLock.
  private var refusedPresses = 0
  /// Any thread. Shortcut presses this engine refused because the previous turn was still
  /// finishing, which is the evidence for or against letting turns overlap.
  public var busyPressCount: Int {
    processingLock.lock()
    defer { processingLock.unlock() }
    return refusedPresses
  }

  // Main-thread-only: true iff the LAST key-down actually started a capture. A key-down
  // refused by a gate (isProcessing, secure input, offline) still delivers its matching
  // key-up, and stopRecording without a matching start would resurrect the PREVIOUS
  // turn's buffer - re-billing the API and re-pasting a stale transcript.
  private var captureActive: Bool = false
  private var capturePending = false
  private var captureGeneration: UInt64 = 0
  // Main-thread-only: the turn being started or held. Each stage of the gesture replaces it,
  // and key-up hands the finished value to sessionQueue.
  private var pendingTurn: TurnContext
  // Main-thread-only: true once the missing-microphone-permission refusal has been logged,
  // so holding the shortcut does not repeat the same error line (audit F16).
  private var loggedMicrophoneDenied = false
  // Main-thread-only: sleep, wake and screen-lock observers with the center each one is
  // registered on, removed in stop() (audit F33).
  private var powerObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []

  // Main-thread-only hold-to-lock state. turnLocked: the hold outlasted HOLD_TO_LOCK, so
  // the physical release is a non-event and the NEXT key-down finishes the turn.
  // lockWorkItem fires the lock; lockLimitWorkItem finishes a locked turn nobody came back
  // for. Any key-up that really finishes the turn cancels both, and the lock item re-checks
  // captureActive so a release a few ms before it fires can never lock a turn that ended.
  private var turnLocked: Bool = false
  private var lockWorkItem: DispatchWorkItem?
  private var lockLimitWorkItem: DispatchWorkItem?
  private var sessionLimitWorkItem: DispatchWorkItem?
  // Main-thread-only: the deferred "Getting ready" pill (audit F10) and the instant of the
  // last key-up that really finished a turn, which separates a double-tap bounce from a
  // deliberate cancel press (audit F11).
  private var startingNoticeWorkItem: DispatchWorkItem?
  private var lastKeyUpTime: TimeInterval = 0

  // sessionQueue-only: the turn being finished, and what it measured about itself. Both are
  // assigned whole when a capture is handed over, so nothing carries over between turns.
  var turn: TurnContext
  var evidence = TurnEvidence()
  // sessionQueue-only: the capture is still draining on finalizeQueue, and whether the user
  // cancelled the turn in the meantime.
  private var finalizing = false
  private var cancelledWhileFinalizing = false

  // sessionQueue-only: consecutive turns that ended with no speech detected. Three in a row
  // is the signature of a dead input (mic permission revoked, wrong device) - worth a hint.
  private var consecutiveNoSpeechTurns = 0

  // Peak level, in dBFS, below which a captured clip is treated as room tone rather than
  // speech - below this peak no speech exists in the clip, so don't bill an API call for it.
  private let silentClipPeakDb: Double = -55.0

  // Peak alone can't catch silence: the physical hotkey click sits inside every capture's
  // pre-roll and spikes the peak above silentClipPeakDb. A click is a 1-2 frame transient,
  // while even the shortest word sustains 100ms+ of energy, so a clip with at most this many
  // 20ms frames above TRAIL_SILENCE_DB is also gated as silent.
  private let silentClipMaxSpeechFrames = 2

  // When the live STT model reports "no speech recognized" AND the clip has fewer speech-energy
  // frames than this, that verdict is trusted as an authoritative empty turn - the REST fallback
  // is suppressed (flash-lite hallucinates plausible greetings when handed room tone). With
  // this many frames or more, the fallback still runs: a stalled-but-connected WS must not be
  // able to drop a real dictation.
  private let wsNoSpeechTrustFrames = 5

  // Written on sessionQueue when a capture ends, read on main at the next key-down.
  private let captureTimingLock = NSLock()
  private var lastCaptureEndUptime: TimeInterval?

  // sessionQueue-only. Notes that a capture finished, whatever its outcome, and what it
  // measured. Call once per stopRecording call, before anything can build this turn's row.
  private func noteCaptureFinished(_ capture: CapturedAudio) {
    captureTimingLock.lock()
    lastCaptureEndUptime = ProcessInfo.processInfo.systemUptime
    captureTimingLock.unlock()
    evidence = TurnEvidence()
    evidence.onsetDb = audioCapture.onsetDbInTurn
    evidence.finalize = capture.finalize
  }

  // Serial queue that owns all turn lifecycle state below. Both the WS commit completion and
  // the REST fallback timer used to race directly against a captured `var didFallback` bool
  // with no synchronization, so a slow-arriving WS result and a just-fired fallback timer could
  // both call handleTranscribedText and paste the turn twice. Funneling every route through
  // this serial queue makes turn settlement a single-writer state machine.
  let sessionQueue = DispatchQueue(
    label: "com.adhishthite.tok.session", qos: .userInteractive)
  // Runs the trailing capture, which can wait up to POST_ROLL_MAX_MS for the speaker to stop.
  // Holding sessionQueue for that long would leave a cancel, a timer or a route callback
  // waiting behind it.
  private let finalizeQueue = DispatchQueue(
    label: "com.adhishthite.tok.finalize", qos: .userInteractive)
  private var currentTurnId: UInt64 = 0
  var turnSettled: Bool = false
  private var pendingFallbackTimer: DispatchWorkItem?
  private var pendingTurnDeadline: DispatchWorkItem?
  // sessionQueue-only: the "still working" notice for a turn that outlives the first beat.
  private var pendingProgressNotice: DispatchWorkItem?
  // sessionQueue-only: retired live clients and superseded history stores waiting out the
  // trailing usage grace period after a live settings change. Flushed immediately on stop().
  private var pendingRetiredCleanups: [UUID: (workItem: DispatchWorkItem, cleanup: () -> Void)] =
    [:]
  // sessionQueue-only per-route terminal state for the current turn, reset when the turn id
  // increments (audit F21). A failed REST hedge must not end a turn whose live commit is
  // still in flight, so the arbiter needs to know which routes can still answer.
  var wsCommitInFlight = false
  var wsTerminal = false
  var restTerminal = false
  var lastRestError: Error?
  // REST answered with no text. That is an answer, not a failure: it must neither end a turn
  // the live route can still finish nor read as an error at the deadline. restResent is true
  // once the one allowed re-send after an empty answer was used.
  var restReturnedEmpty = false
  var restResent = false
  // sessionQueue-only. turnHasResult: a transcript reached settle(), so a cancel from here
  // on must not destroy it. turnCopyOnlyRequested: Escape arrived after that point, so the
  // text goes to the clipboard instead of the destination (review of PR 7).
  private var turnHasResult = false
  private var turnCopyOnlyRequested = false
  lazy var postProcessingStage = PostProcessingStage(queue: sessionQueue)
  var pendingRestRequest: CancellableRequest?
  var restAttemptStart: TimeInterval?
  /// sessionQueue-only. The turn's REST payload, encoded on the first REST call and reused by
  /// the hedge, the fallback and the empty-transcript retry (#16).
  private(set) var turnRestAudio: (turnId: UInt64, audio: (data: Data, mimeType: String))?
  typealias RestResult = Result<
    (text: String, latencyMs: Double, inputTokens: Int?, outputTokens: Int?), Error
  >
  /// sessionQueue-only. The REST call itself, replaceable so a test can answer for the service.
  lazy var restTranscribe:
    (_ audio: (data: Data, mimeType: String), _ completion: @escaping (RestResult) -> Void) ->
      CancellableRequest = { [unowned self] audio, completion in
        let config = turn.configuration
        return GeminiRestClient.transcribe(
          audio: audio, apiKey: config.geminiApiKey, model: config.geminiModel,
          languageCodes: config.languageCodes, customVocabulary: config.recognitionVocabulary,
          smartTranscription: config.smartTranscription, completion: completion)
      }
  var playReleaseSound: (_ volumeScale: Float) -> Void = {
    SoundManager.playReleaseSound(volumeScale: $0)
  }

  // Main-thread-only: pending mic release for MIC_IDLE_TIMEOUT, or for MIC_WARM_HOLD_SECONDS
  // when the mic opens on demand. Cancelled on every key-down. The idle timeout is re-armed
  // whenever a turn finishes; a warm hold is armed only by a spoken capture.
  var micIdleWorkItem: DispatchWorkItem?
  var scheduleRejectedTurnUI: (@escaping () -> Void) -> Void = { action in
    DispatchQueue.main.async(execute: action)
  }

  // Main-thread-only: the delayed duck for the current turn. Ducking waits ~350ms so the
  // begin earcon plays at full volume (an immediate duck swallowed it - "my sounds
  // disappeared"); the item itself checks captureActive so a micro-click turn that already
  // restored can never leave the output stuck ducked.
  private var pendingDuckItem: DispatchWorkItem?

  /// Main-thread-only. Schedules the mic to be released after the configured idle window so
  /// the macOS mic indicator turns off between dictation sessions; 0 disables the timeout.
  private func scheduleMicIdleRelease() {
    updateShortcutTurnState()
    guard !captureActive, !capturePending, !isBusy else { return }
    // Every turn ends here on main - the spot to apply a lid flip or a live settings change
    // that arrived mid-turn.
    TextInjector.discardPreparedClipboard()
    audioCapture.applyPendingReselect()
    applyPendingLiveConfiguration()
    if !config.keepMicrophoneWarm {
      // A warm hold armed by this turn's speech outlives the turn and releases the mic itself.
      if micIdleWorkItem == nil { audioCapture.suspendEngine() }
      return
    }
    micIdleWorkItem?.cancel()
    micIdleWorkItem = nil
    guard config.micIdleTimeoutSec > 0 else { return }

    let item = DispatchWorkItem { [weak self] in
      guard let self = self else { return }
      self.micIdleWorkItem = nil
      self.audioCapture.suspendEngine { [weak self] in
        guard let self, !self.capturePending, !self.captureActive, !self.isStopping else { return }
        self.feedback.micReleased()
        Log.info("MIC", "Microphone released after inactivity.")
      }
    }
    micIdleWorkItem = item
    DispatchQueue.main.asyncAfter(
      deadline: .now() + Double(config.micIdleTimeoutSec), execute: item)
  }

  /// Main-thread-only. Releases a microphone that opens on demand once its capture is over:
  /// now, or after MIC_WARM_HOLD_SECONDS when the capture held speech. Does nothing when the
  /// microphone stays warm, or when a newer capture already owns it.
  private func releaseOnDemandMicrophone(holdAfterSpeech: Bool = false) {
    guard !config.keepMicrophoneWarm, !captureActive, !capturePending else { return }
    micIdleWorkItem?.cancel()
    micIdleWorkItem = nil
    // Read here, not on sessionQueue, so a hold that Settings just turned off is never armed.
    let holdSeconds = holdAfterSpeech && !isStopping ? hot.micWarmHoldSeconds : 0
    guard holdSeconds > 0 else {
      audioCapture.suspendEngine()
      return
    }
    let item = DispatchWorkItem { [weak self] in
      guard let self else { return }
      self.micIdleWorkItem = nil
      self.audioCapture.suspendEngine()
      Log.debug("MIC", "Microphone released after the warm hold.")
    }
    micIdleWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + Double(holdSeconds), execute: item)
  }

  public init(config: EngineConfiguration, delivery: Delivery = .paste) {
    self.delivery = delivery
    self.hotSettings = HotSettings(config)
    self.audioCapture = AudioCaptureEngine(
      preRollMs: config.preRollMs, chunkMs: config.chunkMs, silenceFlushMs: config.silenceFlushMs,
      inputDevice: config.inputDevice)
    let route = LiveRoute(
      configuration: config, client: Self.liveClient(for: config),
      history: config.historyEnabled ? HistoryStore(config: config) : nil)
    self.liveRoute = route
    self.turn = Self.idleTurn(route)
    self.pendingTurn = self.turn
    if let history = route.history { wire(history) }
    if let client = route.client { wireUsage(client, history: route.history) }
    if config.learnCorrections, !config.historyEnabled {
      // Without history there is nowhere to store a correction, so the watcher would
      // read the destination window over Accessibility for nothing (audit F33).
      Log.warn(
        "LEARN",
        "Learn from typed corrections is on, but Save dictation history is off, so corrections are not saved. Turn on Save dictation history in Settings to keep them."
      )
    }
    self.correctionWatcher = Self.correctionWatcher(for: route)
  }

  static func liveClient(for config: EngineConfiguration) -> GeminiLiveClient? {
    guard config.enableLiveWebSocket, !config.geminiApiKey.isEmpty else { return nil }
    return GeminiLiveClient(
      apiKey: config.geminiApiKey,
      model: config.geminiLiveModel,
      smartTranscription: config.smartTranscription,
      languageCodes: config.languageCodes,
      customVocabulary: config.recognitionVocabulary,
      vadMode: config.vadMode,
      vadSilenceMs: config.vadSilenceMs,
      endpointAligned: config.wsEndpointAligned)
  }

  private static func correctionWatcher(for route: LiveRoute) -> CorrectionWatcher? {
    guard route.configuration.learnCorrections, let history = route.history else { return nil }
    return CorrectionWatcher(config: route.configuration, history: history)
  }

  /// The placeholder between turns: aimed at nothing, on the current route.
  private static func idleTurn(_ route: LiveRoute) -> TurnContext {
    TurnContext(
      turnID: 0, target: nil, configuration: route.configuration,
      settings: HotSettings(route.configuration), liveClient: route.client, keyDownUptime: 0)
  }

  private func wire(_ history: HistoryStore) {
    // A failed history write is otherwise only a log line; Settings shows this (audit F29).
    // onError arrives on the history queue, so the hop to main is this wiring's job.
    history.onError = { [weak self] message in
      DispatchQueue.main.async { self?.delegate?.engineDidEmit(.historyError(message)) }
    }
  }

  /// History pairs late counts with the prices recorded under the same turn token.
  private func wireUsage(_ client: GeminiLiveClient, history: HistoryStore?) {
    client.onTrailingUsageUpdate = { [weak history] token, inputTokens, outputTokens in
      history?.updateTurnUsage(
        token: token,
        usage: TurnUsage(
          inputTokens: inputTokens, outputTokens: outputTokens, transcriptionCostUSD: nil))
    }
  }

  /// Streaming text, rejections and connection telemetry for a client that is about to connect.
  private func wireEvents(_ client: GeminiLiveClient) {
    let textDelivery = MainQueueDelivery<String> { [weak self] text in
      self?.feedback.updateLiveText(text)
    }
    client.onLiveTextUpdate = { text in textDelivery.submit(text) }
    client.onAuthRejected = { [weak self, weak client] in
      self?.reportLiveRejection(client, message: "API key rejected. Check the key in Settings.")
    }
    client.onSetupRejected = { [weak self, weak client] in
      self?.reportLiveRejection(
        client, message: "Live setup rejected. Check the live model and vocabulary in Settings.")
    }
    // Connection lifecycle telemetry: async on the history queue, never shown in
    // UI. May fire from main, sendQueue, or settleQueue; recordConnectionEvent only ever
    // does queue.async, so this never blocks whichever thread the event happened on.
    client.onConnectionEvent = { [weak self] kind, turnOpen, socketAgeS in
      self?.history?.recordConnectionEvent(kind: kind, turnOpen: turnOpen, socketAgeS: socketAgeS)
    }
  }

  // Only the turn arbiter may end an active dictation. REST is still available.
  private func reportLiveRejection(_ client: GeminiLiveClient?, message: String) {
    DispatchQueue.main.async { [weak self, weak client] in
      guard let self, let client, client === self.liveClient, !self.isStopping else { return }
      if self.capturePending || self.captureActive || self.isBusy {
        self.feedback.showProcessingStatus("Live unavailable. Using backup route.")
      } else {
        self.feedback.showError(message: message)
      }
    }
  }

  /// Main thread. Applies settings the live session and the streaming frames read, without
  /// touching the microphone, the shortcut or the overlay. A turn in progress finishes on the
  /// client and the settings it started with, and the change follows it.
  public func applyLiveConfiguration(_ configuration: EngineConfiguration) {
    guard !isStopping else { return }
    pendingLiveConfiguration = configuration
    applyPendingLiveConfiguration()
  }

  /// Main thread.
  private func applyPendingLiveConfiguration() {
    guard let configuration = pendingLiveConfiguration, !isStopping, !capturePending,
      !captureActive, !isBusy
    else { return }
    pendingLiveConfiguration = nil
    let previous = currentRoute
    let client = makeLiveClient(configuration)
    // The store stamps the streaming settings on every row, so a change to one needs a new store.
    let old = previous.configuration
    let keepsHistory =
      old.chunkMs == configuration.chunkMs && old.silenceFlushMs == configuration.silenceFlushMs
      && old.wsEndpointAligned == configuration.wsEndpointAligned
    let history =
      keepsHistory || previous.history == nil
      ? previous.history : HistoryStore(config: configuration)
    if !keepsHistory, let history { wire(history) }
    if let client {
      wireUsage(client, history: history)
      if pipelineStarted { wireEvents(client) }
    }
    let next = LiveRoute(configuration: configuration, client: client, history: history)
    liveClientLock.lock()
    liveRoute = next
    liveClientLock.unlock()

    pendingTurn = Self.idleTurn(next)
    audioCapture.applyStreaming(
      chunkMs: configuration.chunkMs, silenceFlushMs: configuration.silenceFlushMs)
    correctionWatcher?.cancelPending()
    correctionWatcher = Self.correctionWatcher(for: next)
    logVocabularySize(configuration)
    if pipelineStarted { client?.connect() }
    Log.info("SETTINGS", "Live settings applied without restarting the engine.")
    // Behind everything the previous turn queued and ahead of everything the next one will.
    // Closing a store waits for its queue, so it must not happen on main.
    sessionQueue.async { [self] in
      turn = Self.idleTurn(next)
      let oldHistory = keepsHistory ? nil : previous.history
      if let client = previous.client, client.retireForUsage() {
        // Keep the old store available until incoming usage has been queued.
        let id = UUID()
        let cleanup = {
          client.shutdown()
          oldHistory?.close()
        }
        let item = DispatchWorkItem { [weak self] in
          guard let self, self.pendingRetiredCleanups.removeValue(forKey: id) != nil else { return }
          cleanup()
        }
        self.pendingRetiredCleanups[id] = (item, cleanup)
        self.sessionQueue.asyncAfter(
          deadline: .now() + GeminiLiveClient.retiredUsageGraceSeconds, execute: item)
      } else {
        previous.client?.shutdown()
        oldHistory?.close()
      }
    }
  }

  private func logVocabularySize(_ config: EngineConfiguration) {
    if config.customVocabularyDropped > 0 {
      Log.warn(
        "VOCAB",
        "\(config.customVocabularyDropped) vocabulary terms beyond the \(EngineConfiguration.vocabularyLimit)-term limit were not sent. Recognition works best near \(EngineConfiguration.vocabularyRecommended) terms."
      )
    } else if config.recognitionVocabulary.count > EngineConfiguration.vocabularyRecommended {
      Log.info(
        "VOCAB",
        "\(config.recognitionVocabulary.count) vocabulary terms sent. Recognition works best near \(EngineConfiguration.vocabularyRecommended) terms."
      )
    }
  }

  public func start() {
    SoundManager.prepare()
    logVocabularySize(config)
    // Connectivity truth for the key-down offline gate.
    NetworkMonitor.shared.start()

    guard PermissionChecker.verifyAll().accessibility,
      PermissionChecker.verifyAll().microphone, CGPreflightListenEventAccess()
    else {
      feedback.showError(
        message: "Grant microphone, Accessibility, and Input Monitoring access in Tok.")
      return
    }
    guard !config.geminiApiKey.isEmpty else {
      feedback.showError(message: "Add a Gemini API key to start dictating.")
      return
    }
    startPipeline()

    // 5. Setup Hotkey Listener
    let binding = HotkeyManager.KeyBinding.from(string: config.hotkey)
    let hotkey = HotkeyManager(binding: binding, mode: config.hotkeyMode)

    hotkey.onKeyDown = { [weak self] in
      self?.handleKeyDown()
    }

    hotkey.onKeyUp = { [weak self] eventTime in
      self?.handleKeyUp(eventTime: eventTime)
    }

    hotkey.onChord = { [weak self] in
      self?.handleChord()
    }

    hotkey.onCancelKey = { [weak self] in
      self?.handleCancel(source: "escape")
    }

    guard hotkey.start() else {
      Log.error(
        "HOTKEY",
        "Could not detect the shortcut. Enable Input Monitoring and Accessibility for Tok."
      )
      feedback.showError(message: "Enable Input Monitoring and Accessibility for Tok.")
      return
    }
    self.hotkeyManager = hotkey

    feedback.ready()
  }

  /// Main thread. Starts a `.sink` engine for the latency harness: the same capture,
  /// socket, and power wiring as `start()`, but no global shortcut, so neither
  /// Accessibility nor Input Monitoring is required. Returns false when the microphone is
  /// not authorized or the API key is missing. Turns are driven by `harnessKeyDown()` and
  /// `harnessKeyUp()`.
  public func startHeadless() -> Bool {
    precondition(isHeadless, "startHeadless requires a .sink delivery")
    NetworkMonitor.shared.start()
    guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      !config.geminiApiKey.isEmpty
    else { return false }
    startPipeline()
    feedback.ready()
    return true
  }

  /// Main thread. The shortcut press, for a `.sink` engine. Runs the same gates and
  /// capture start as a physical key-down.
  public func harnessKeyDown() {
    precondition(isHeadless, "harnessKeyDown requires a .sink delivery")
    handleKeyDown()
  }

  /// Main thread. The shortcut release, for a `.sink` engine.
  public func harnessKeyUp() {
    precondition(isHeadless, "harnessKeyUp requires a .sink delivery")
    handleKeyUp()
  }

  /// Any thread. True once the Live session is set up, through the client's own lock.
  public var isLiveReady: Bool { liveClient?.isReady ?? false }

  /// Main thread. Capture, Live socket, REST pre-warm, and sleep/wake wiring shared by
  /// `start()` and `startHeadless()`.
  private func startPipeline() {
    pipelineStarted = true
    // 3. Initialize Audio Capture Engine
    audioCapture.onCaptureInterrupted = { [weak self] _ in
      guard let self = self, self.captureActive else { return }
      self.turnLocked = false
      self.handleKeyUp(finish: "input_interrupted")
    }
    if !audioCapture.setup(startImmediately: config.keepMicrophoneWarm) {
      Log.warn("MIC", "Microphone unavailable; recovery will retry.")
    }
    if !config.keepMicrophoneWarm {
      // Construct the input node ahead of the first shortcut without starting audio I/O.
      audioCapture.prepareInput { _ in }
    }

    // The mic idle countdown starts at launch: no dictation for the configured window
    // releases the mic until the next key-down.
    scheduleMicIdleRelease()

    // Wire audio chunks to Gemini Live WebSocket streaming
    audioCapture.onAudioChunk = { [weak self] chunk in
      self?.liveClient?.sendAudioChunk(chunk)
    }

    // Wire audio level (dB) to Floating HUD
    let levelDelivery = MainQueueDelivery<Double> { [weak self] db in
      self?.feedback.updateAudioLevel(db: db)
    }
    audioCapture.onAudioLevel = { db in levelDelivery.submit(db) }

    // 4. Pre-warm Gemini Live WebSocket & wire streaming text to HUD
    if let liveClient {
      wireEvents(liveClient)
      liveClient.connect(reason: "startup")
    }

    // Pre-warm the REST fallback route's connection (DNS + TCP + TLS handshake) so that if
    // the REST fallback is ever needed, it isn't paying cold-connection cost on the critical
    // path. Uses the session GeminiRestClient makes its calls from: another session would warm a
    // pool no fallback reads, and this one never follows a redirect with the API key.
    if !config.geminiApiKey.isEmpty {
      let prewarmStart = ProcessInfo.processInfo.systemUptime
      var prewarmRequest = URLRequest(url: GeminiEndpoint.modelListURL)
      prewarmRequest.timeoutInterval = 10.0
      prewarmRequest.setValue(config.geminiApiKey, forHTTPHeaderField: "x-goog-api-key")
      PostProcessingRedirectPolicy.transcriptionSession.dataTask(with: prewarmRequest) {
        _, response, _ in
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - prewarmStart) * 1000.0
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        Log.debug(
          "REST", "Connection pre-warmed (\(String(format: "%.0f", elapsedMs))ms, HTTP \(status))"
        )
      }.resume()
    }

    registerPowerObservers()
  }

  /// Main thread. Releases the mic before sleep (suspendEngine refuses mid-dictation), and puts
  /// the live client to sleep on wake and on screen lock. A socket often survives system sleep
  /// half-dead, accepting sends and never answering, so it is dropped rather than trusted; the
  /// next key-down opens a fresh one. Nothing here connects: an idle Mac needs no session.
  /// The observers are kept so stop() can remove them: a settings change restarts the engine,
  /// and an un-removed observer would fire once per past start (audit F33).
  func registerPowerObservers(
    workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
    distributed: NotificationCenter = DistributedNotificationCenter.default()
  ) {
    observePower(NSWorkspace.willSleepNotification, on: workspace) { engine in
      engine.audioCapture.suspendEngine()
      Log.info("POWER", "System sleeping - mic released.")
    }
    observePower(NSWorkspace.didWakeNotification, on: workspace) { engine in
      Log.info("POWER", "System woke - live session parked until the next dictation.")
      engine.liveClient?.parkAfterSystemWake()
    }
    observePower(Notification.Name("com.apple.screenIsLocked"), on: distributed) { engine in
      engine.liveClient?.park()
    }
  }

  private func observePower(
    _ name: Notification.Name, on center: NotificationCenter,
    action: @escaping (DictationEngine) -> Void
  ) {
    let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
      if let self { action(self) }
    }
    powerObservers.append((center, token))
  }

  /// Replaces the hot-applied settings from a fresh configuration. Main thread. Keys whose
  /// consumers read `hot` (or the HUD, which the store updates itself) have the `.hot` scope
  /// in SettingCatalog.
  public func applyHotSettings(from configuration: EngineConfiguration) {
    hotLock.lock()
    hotSettings = HotSettings(configuration)
    hotLock.unlock()
    // Turning the warm hold off must also end the hold in progress. Every key-down clears the
    // item, so an armed one means no capture is using the microphone.
    if configuration.micWarmHoldSeconds == 0, micIdleWorkItem != nil {
      releaseOnDemandMicrophone()
    }
    Log.configure(
      delegate: delegate, apiKey: config.geminiApiKey, privacyMode: configuration.privacyMode)
  }

  private func recordTurn(_ record: TurnRecord) {
    // Every row gets the turn's evidence, whatever path built it.
    var stamped = record
    if stamped.captureStartMs == nil { stamped.captureStartMs = turn.captureStartMs }
    if stamped.firstInterimMs == nil { stamped.firstInterimMs = evidence.firstInterimMs }
    // Key timing, capture settings, and key-down readiness, filled the same way.
    if stamped.keyDownEpoch == nil { stamped.keyDownEpoch = turn.keyDownEpoch }
    if stamped.keyUpEpoch == nil { stamped.keyUpEpoch = turn.keyUpEpoch }
    if stamped.experimentTag == nil { stamped.experimentTag = turn.settings.experimentTag }
    if stamped.micStateAtKeydown == nil { stamped.micStateAtKeydown = turn.micStateAtKeydown }
    if stamped.msSincePrevCapture == nil { stamped.msSincePrevCapture = turn.msSincePrevCapture }
    if stamped.prerollMsUsed == nil { stamped.prerollMsUsed = turn.prerollMsUsed }
    if stamped.startingNoticeShown == nil { stamped.startingNoticeShown = turn.startingNoticeShown }
    if stamped.onsetDb == nil { stamped.onsetDb = evidence.onsetDb }
    // How the capture finished, filled the same way.
    if let finalize = evidence.finalize {
      if stamped.finalizeExit == nil { stamped.finalizeExit = finalize.exit }
      if stamped.finalizeDrainMs == nil { stamped.finalizeDrainMs = finalize.drainMs }
      if stamped.trailWaitMs == nil { stamped.trailWaitMs = finalize.trailWaitMs }
      if stamped.bankedQuietMs == nil { stamped.bankedQuietMs = finalize.bankedQuietMs }
      if stamped.quietResets == nil { stamped.quietResets = finalize.quietResets }
      if stamped.trailPeakDb == nil { stamped.trailPeakDb = finalize.trailPeakDb }
      if stamped.noiseFloorDb == nil { stamped.noiseFloorDb = finalize.noiseFloorDb }
      if stamped.quietThresholdDb == nil { stamped.quietThresholdDb = finalize.quietThresholdDb }
    }
    // Connection readiness at key-down, filled the same way.
    if stamped.socketStateAtKeydown == nil {
      stamped.socketStateAtKeydown = turn.socketStateAtKeydown
    }
    if stamped.socketAgeMs == nil { stamped.socketAgeMs = turn.socketAgeMs }
    history?.record(stamped, token: turn.turnToken, prices: turn.settings)
    delegate?.engineDidEmit(.turnSettled(stamped))
  }

  public func stop() {
    processingLock.lock()
    stopping = true
    processingLock.unlock()
    pendingLiveConfiguration = nil
    capturePending = false
    captureGeneration &+= 1
    captureActive = false
    turnLocked = false
    lockWorkItem?.cancel()
    lockLimitWorkItem?.cancel()
    sessionLimitWorkItem?.cancel()
    sessionLimitWorkItem = nil
    micIdleWorkItem?.cancel()
    pendingDuckItem?.cancel()
    startingNoticeWorkItem?.cancel()
    startingNoticeWorkItem = nil
    correctionWatcher?.cancelPending()
    for observer in powerObservers { observer.center.removeObserver(observer.token) }
    powerObservers.removeAll()
    hotkeyManager?.stop()
    audioCapture.stopEngine()
    AudioDucker.shared.restore()
    sessionQueue.async { [self] in
      self.currentTurnId &+= 1
      self.turnSettled = true
      self.pendingRestRequest?.cancel()
      self.postProcessingStage.cancel()
      self.pendingFallbackTimer?.cancel()
      self.pendingTurnDeadline?.cancel()
      self.pendingProgressNotice?.cancel()
      let cleanups = Array(self.pendingRetiredCleanups.values)
      self.pendingRetiredCleanups.removeAll()
      for entry in cleanups {
        entry.workItem.cancel()
        entry.cleanup()
      }
      self.liveClient?.shutdown()
      self.releaseTurnAudio()
      self.history?.close()
    }
  }

  // Hold length that locks a turn, or nil when the feature is off. Toggle mode already
  // maps press/press to start/stop, so a lock would only swallow its own stop press.
  private var holdToLockInterval: TimeInterval? {
    guard config.holdToLockSec > 0, config.hotkeyMode != "toggle" else { return nil }
    return config.holdToLockSec
  }

  /// Main thread. Tells the shortcut listener whether Escape has a turn to cancel.
  private func updateShortcutTurnState() {
    hotkeyManager?.setTurnActive(capturePending || captureActive || turnLocked || isBusy)
  }

  private func handleKeyDown() {
    guard !isStopping else { return }
    defer {
      if !captureActive && !capturePending { hotkeyManager?.resetToggle() }
      updateShortcutTurnState()
    }
    // A press while locked is the finish gesture, standing in for the release that was
    // ignored. The physical key-up that follows finds captureActive false and is dropped.
    if turnLocked {
      turnLocked = false
      handleKeyUp(finish: "lock_press")
      return
    }

    processingLock.lock()
    // Protect re-entrancy / double-tap race
    let busy = isProcessing
    if busy { refusedPresses += 1 }
    let refused = refusedPresses
    processingLock.unlock()
    if busy {
      // A press inside the bounce window is the tail of the gesture that just ended: the
      // post-roll drain is still running and the turn deserves to finish. A later press is
      // the user asking to stop a turn that is waiting on the network (audit F11).
      let sinceKeyUp = ProcessInfo.processInfo.systemUptime - lastKeyUpTime
      let isBounce = sinceKeyUp < Self.cancelPressGraceSec
      Log.info(
        "HOTKEY",
        "busy_press count=\(refused) action=\(isBounce ? "wait" : "cancel") since_key_up_ms=\(Int(sinceKeyUp * 1000))"
      )
      if isBounce {
        feedback.showBusy()
      } else {
        handleCancel(source: "press")
      }
      return
    }
    guard acceptsNewCaptures, !capturePending, !captureActive else { return }

    // Refuse to start a turn while secure input is held (password field, Terminal's Secure
    // Keyboard Entry, ...) - synthesized keystrokes and clipboard pastes into it can fail or
    // leak. Checked here, not just at paste time, so we never spin up the mic for a turn
    // that can only end in copy-only.
    if SecureInputMonitor.isActive {
      let holder = SecureInputMonitor.holderName()
      Log.warn(
        "SECURE",
        "Secure input is held by \(holder ?? "another app") - dictation blocked (password field?)")
      if hot.soundFeedback {
        SoundManager.playErrorSound()
      }
      feedback.showError(message: "Secure input active. Dictation blocked.")
      return
    }

    // Microphone permission can be revoked while Tok runs. Refuse the turn at the shortcut
    // and name the fix, instead of recording silence until the third no-speech turn names
    // it (audit F16). The 3-turn heuristic still covers a wrong input device.
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      if !loggedMicrophoneDenied {
        loggedMicrophoneDenied = true
        Log.error(
          "MIC",
          "Microphone access is not authorized. Enable Tok in System Settings > Privacy & Security > Microphone."
        )
      }
      if hot.soundFeedback {
        SoundManager.playErrorSound()
      }
      feedback.showError(message: "Microphone access is off. Enable Tok in System Settings.")
      return
    }
    loggedMicrophoneDenied = false

    // Offline fast-fail: say so in 0ms instead of recording a clip whose WS and REST
    // routes will both time out ~10s later.
    if !NetworkMonitor.shared.isOnline {
      Log.warn("NET", "No internet connection - dictation blocked.")
      if hot.soundFeedback {
        SoundManager.playErrorSound()
      }
      feedback.showError(message: "No internet connection")
      return
    }

    let keyDownUptime = ProcessInfo.processInfo.systemUptime
    captureTimingLock.lock()
    let previousCaptureEnd = lastCaptureEndUptime
    captureTimingLock.unlock()

    micIdleWorkItem?.cancel()
    micIdleWorkItem = nil

    capturePending = true
    captureGeneration &+= 1
    let generation = captureGeneration
    // "warm" when the mic was already running when this key-down was decided -
    // the same instant that decides whether the "Getting ready" pill is even scheduled.
    let micWasWarm = audioCapture.isEngineRunning
    // The app in front now is where the text is meant to go; it is compared again right
    // before the paste. Keep key-down strictly synchronous with NSWorkspace (no AX IPC on main,
    // and no delayed retargeting that could redirect to an accessory panel opened after key-down).
    pendingTurn = TurnContext(
      turnID: generation,
      target: NSWorkspace.shared.frontmostApplication.map(FrontmostApp.init),
      configuration: config, settings: hot, liveClient: liveClient, keyDownUptime: keyDownUptime,
      keyDownEpoch: Date().timeIntervalSince1970,
      micStateAtKeydown: micWasWarm ? "warm" : "cold",
      msSincePrevCapture: previousCaptureEnd.map { (keyDownUptime - $0) * 1000 },
      input: audioCapture.currentInput)
    // A parked client reconnects alongside the microphone start, so the handshake is paid for
    // while the user starts to speak.
    pendingTurn.liveClient?.wakeIfParked()
    if !micWasWarm { scheduleStartingNotice(generation: generation) }
    audioCapture.ensureReady { [weak self] ready in
      guard let self = self, self.capturePending, self.captureGeneration == generation else {
        return
      }
      self.capturePending = false
      // Readiness answered: beginCapture's listening pill, or the error below, is the
      // right thing to show now.
      self.cancelStartingNotice()
      guard ready else {
        self.hotkeyManager?.resetToggle()
        self.feedback.showError(message: "Microphone unavailable. Try again.")
        if self.hot.soundFeedback { SoundManager.playErrorSound() }
        self.scheduleMicIdleRelease()
        return
      }
      self.beginCapture(generation: generation)
    }
  }

  /// How long a lone hold must last before the "Getting ready" pill appears. A chord's
  /// second key lands within about 120 ms of the modifier, so waiting this long means
  /// Fn plus Delete never flashes an overlay (audit F10). A microphone that becomes ready
  /// sooner replaces the pill with the listening one anyway.
  static let startingNoticeDelay: TimeInterval = 0.12

  /// How long after a key-up a shortcut press is still read as an eager re-press rather
  /// than a cancel (audit F11). One second covers the bounce of the gesture itself and the
  /// median turn (about 550 ms measured), so a fast next phrase never discards the one
  /// that is about to paste; a press later than this targets a turn stuck on the network.
  static let cancelPressGraceSec: TimeInterval = 1.0

  /// Main thread. Defers the readiness pill so a chord can cancel it before it is seen.
  private func scheduleStartingNotice(generation: UInt64) {
    cancelStartingNotice()
    let item = DispatchWorkItem { [weak self] in
      guard let self = self, self.captureGeneration == generation,
        self.capturePending || self.captureActive
      else { return }
      self.startingNoticeWorkItem = nil
      self.pendingTurn = self.pendingTurn.showingStartingNotice()
      self.feedback.showStarting()
    }
    startingNoticeWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.startingNoticeDelay, execute: item)
  }

  /// Main thread.
  private func cancelStartingNotice() {
    startingNoticeWorkItem?.cancel()
    startingNoticeWorkItem = nil
  }

  /// Main thread. Another key was pressed while the shortcut was held, so this was a system
  /// chord (Fn plus Delete, Fn plus arrow), not a dictation. Abandon it silently: no sound,
  /// no error pill and no history row - nothing happened that the user asked for (F10).
  private func handleChord() {
    guard !isStopping else { return }
    cancelStartingNotice()
    hotkeyManager?.resetToggle()
    if capturePending {
      // Same retreat as the capturePending branch of handleKeyUp: the readiness callback
      // is disowned by the generation bump and nothing was ever recorded.
      capturePending = false
      captureGeneration &+= 1
      audioCapture.cancelPendingReadiness()
      feedback.hide()
      scheduleMicIdleRelease()
      return
    }
    // A locked turn is not being held, so no key can chord against it.
    guard captureActive, !turnLocked else { return }
    // Info, not debug: this is the only trace of a silently abandoned hold.
    Log.info("HOTKEY", "Another key was pressed during the hold - capture abandoned.")
    discardCapture(record: false, announce: false)
  }

  /// Main thread. The user asked to stop this turn: Escape at any stage, or a second
  /// shortcut press once the turn is network-bound. Nothing is pasted. Audio already sent
  /// to the API cannot be retracted, so a cancel late in the turn still costs its tokens.
  private func handleCancel(source: String) {
    guard !isStopping else { return }
    if capturePending {
      cancelStartingNotice()
      hotkeyManager?.resetToggle()
      capturePending = false
      captureGeneration &+= 1
      audioCapture.cancelPendingReadiness()
      // No capture ever started, so there is no turn to write a row for.
      feedback.showCancelled()
      scheduleMicIdleRelease()
      Log.info("TURN", "Dictation cancelled before the microphone was ready (\(source)).")
      return
    }
    if captureActive {
      // Escape cancels a locked turn too: the user is not holding anything to release.
      cancelStartingNotice()
      hotkeyManager?.resetToggle()
      Log.info("TURN", "Dictation cancelled during capture (\(source)).")
      discardCapture(record: true, announce: true)
      return
    }
    processingLock.lock()
    let busy = isProcessing
    processingLock.unlock()
    guard busy else { return }
    // The arbiter work belongs to sessionQueue, which is serial: a cancel queued behind an
    // abandoned capture runs after it, and the busy re-check inside cancelTurn is what stops
    // it acting on a turn that ended in the meantime. The pill is shown from there too,
    // because a late cancel may keep the transcript instead.
    Log.info("TURN", "Cancel requested while finishing (\(source)).")
    sessionQueue.async { [weak self] in self?.cancelTurn(source: source) }
  }

  /// Main thread. Ends the capture in flight without transcribing it. The audio is drained
  /// and discarded and the live turn is abandoned uncommitted, the pattern the micro-click
  /// guard already uses. isProcessing is set here, before the drain is dispatched, for the
  /// same reason handleKeyUp sets it: stopRecording must not overlap the next key-down.
  /// The sessionQueue block below is the only exit and clears it. Not private, so a test can
  /// cancel a capture without a physical key.
  func discardCapture(record: Bool, announce: Bool) {
    captureActive = false
    // The gesture ended here, so a press right behind it is a bounce, not a cancel.
    lastKeyUpTime = ProcessInfo.processInfo.systemUptime
    turnLocked = false
    let context = pendingTurn.finishing("cancel")
    lockWorkItem?.cancel()
    lockWorkItem = nil
    lockLimitWorkItem?.cancel()
    lockLimitWorkItem = nil
    sessionLimitWorkItem?.cancel()
    sessionLimitWorkItem = nil
    pendingDuckItem?.cancel()
    pendingDuckItem = nil
    if config.duckAudio { AudioDucker.shared.restore() }
    // A chord retreats without a word; a cancel says so.
    if announce { feedback.showCancelled() } else { feedback.hide() }

    processingLock.lock()
    isProcessing = true
    processingLock.unlock()

    sessionQueue.async { [weak self] in
      guard let self = self else { return }
      // Zero grace and zero trail: there is nothing in this clip worth waiting for. The
      // buffers still have to be drained, or the next turn would inherit them.
      let capture = self.audioCapture.stopRecording(
        gracePeriodMs: 0, minTrailMs: 0, maxTrailMs: 0,
        silenceThresholdDb: context.configuration.trailSilenceDb)
      self.turn = context
      self.noteCaptureFinished(capture)
      context.liveClient?.abandonTurn()
      DispatchQueue.main.async { [weak self] in self?.releaseOnDemandMicrophone() }
      if record { self.recordCancelledTurn(audioSeconds: capture.duration) }
      self.releaseTurnAudio()
      self.processingLock.lock()
      self.isProcessing = false
      self.processingLock.unlock()
      DispatchQueue.main.async { [weak self] in self?.scheduleMicIdleRelease() }
    }
  }

  /// sessionQueue-only. Retires the turn in flight. Incrementing currentTurnId is what makes
  /// every route stale: the live commit completion, the REST completion, the fallback timer,
  /// the deadline and the cleanup stage all re-check it, so none of them reaches settle().
  /// settle() therefore stays the sole paste-or-error path; a cancel produces neither, which
  /// is why it does not go through it. Audio already uploaded cannot be recalled.
  func cancelTurn(source: String) {
    guard !isStopping else { return }
    processingLock.lock()
    let busy = isProcessing
    processingLock.unlock()
    // The turn settled between the key press and this block: it already pasted, and a
    // second "cancelled" row would claim otherwise.
    guard busy else { return }
    // The transcript already arrived, so discarding it would lose paid-for words with no
    // trace. A second shortcut press means "next phrase": let the paste finish. Escape means
    // "not here": keep the words on the clipboard instead of pasting them.
    if turnHasResult {
      if source == "escape" {
        turnCopyOnlyRequested = true
        Log.info("TURN", "Cancel arrived after the transcript; copying instead of pasting.")
      } else {
        Log.info("TURN", "Cancel press arrived after the transcript; pasting as normal.")
      }
      return
    }
    // The capture is still draining on finalizeQueue and owns the recording, so the turn stays
    // busy until it hands back; finishTurn writes the row. The user sees the cancel now.
    if finalizing {
      guard !cancelledWhileFinalizing else { return }
      cancelledWhileFinalizing = true
      audioCapture.cancelTrailingCapture()
      turn.liveClient?.abandonTurn()
      DispatchQueue.main.async { [weak self] in self?.feedback.showCancelled() }
      return
    }
    currentTurnId &+= 1
    turnSettled = true
    pendingRestRequest?.cancel()
    pendingRestRequest = nil
    postProcessingStage.cancel()
    pendingFallbackTimer?.cancel()
    pendingFallbackTimer = nil
    pendingTurnDeadline?.cancel()
    pendingTurnDeadline = nil
    pendingProgressNotice?.cancel()
    pendingProgressNotice = nil
    wsCommitInFlight = false
    wsTerminal = true
    restTerminal = true
    turn.liveClient?.abandonTurn()
    recordCancelledTurn(audioSeconds: evidence.audioSeconds)
    releaseTurnAudio()
    processingLock.lock()
    isProcessing = false
    processingLock.unlock()
    DispatchQueue.main.async { [weak self] in
      self?.feedback.showCancelled()
      // A cancelled turn earns no warm hold, even when its capture already armed one.
      self?.releaseOnDemandMicrophone()
      self?.scheduleMicIdleRelease()
    }
  }

  /// sessionQueue-only. Frees the finished turn's recording and its encoded copy, so dictated
  /// audio does not stay in memory until the next turn. Called before isProcessing clears:
  /// after that a new capture may own the buffer.
  private func releaseTurnAudio() {
    turnRestAudio = nil
    audioCapture.releaseRecordedAudio()
  }

  /// The history row for a cancelled turn: no text and no delivery, so the stats query
  /// (which counts outcome='success') and the menu's last-delivery label ignore it.
  private func recordCancelledTurn(audioSeconds: Double?) {
    let config = turn.configuration
    recordTurn(
      TurnRecord(
        outcome: "cancelled",
        text: nil,
        charCount: 0,
        wordCount: 0,
        transport: nil,
        model: nil,
        isLiveRoute: nil,
        fallbackReason: nil,
        audioSeconds: audioSeconds,
        firstTokenMs: nil,
        roundtripMs: nil,
        captureFinalizeMs: nil,
        injectMs: nil,
        totalMs: nil,
        injected: nil,
        inputTokens: nil,
        outputTokens: nil,
        tokensMetered: nil,
        costUSD: nil,
        languageCodes: config.languageCodes.joined(separator: ","),
        smartMode: config.smartTranscription,
        vadMode: config.vadMode,
        error: nil,
        appBundleId: turn.target?.bundleIdentifier,
        appName: turn.target?.name,
        inputDevice: turn.inputDevice,
        inputTransport: turn.inputTransport,
        finishMode: "cancel"
      ))
  }

  private func beginCapture(generation: UInt64) {
    defer { if !captureActive { hotkeyManager?.resetToggle() } }
    guard !SecureInputMonitor.isActive, NetworkMonitor.shared.isOnline else {
      feedback.showError(message: "Dictation unavailable. Check input and connection.")
      scheduleMicIdleRelease()
      return
    }
    // A startup wait must not silently change the intended destination. A sink has none.
    guard
      isHeadless
        || NSWorkspace.shared.frontmostApplication?.processIdentifier
          == pendingTurn.target?.processIdentifier
    else {
      feedback.showError(message: "Focus changed. Press again to dictate.")
      scheduleMicIdleRelease()
      return
    }
    correctionWatcher?.cancelPending()
    pendingTurn.liveClient?.startNewTurn(token: pendingTurn.turnToken)
    guard audioCapture.startRecording() else {
      pendingTurn.liveClient?.abandonTurn()
      feedback.showError(message: "Microphone unavailable. Try again.")
      scheduleMicIdleRelease()
      return
    }
    captureActive = true
    pendingTurn = pendingTurn.capturing(
      at: ProcessInfo.processInfo.systemUptime, input: audioCapture.currentInput,
      prerollMsUsed: audioCapture.preRollMsUsedInTurn)
    if hot.soundFeedback { SoundManager.playStartSound() }
    feedback.showListening(lockAfter: holdToLockInterval)
    feedback.captureStarted(
      pid: pendingTurn.target?.processIdentifier, followFocus: hot.hudFollowFocus)
    prepareClipboard(for: pendingTurn.target)
    armHoldToLock()
    armSessionLimit()

    // Duck AFTER the begin earcon has played, not with it - Talkify's ordering. The
    // 350ms delay covers the cue; captureActive gates the item so it can't fire after
    // a short turn has already restored.
    if config.duckAudio {
      let duckItem = DispatchWorkItem { [weak self] in
        guard let self = self, self.captureActive else { return }
        self.pendingDuckItem = nil
        AudioDucker.shared.duck(toFraction: Float(self.config.duckFraction))
      }
      pendingDuckItem = duckItem
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: duckItem)
    }
  }

  /// Main-thread-only, as a capture starts. Reads the clipboard while the user speaks, so the
  /// paste does not wait for it. Text that will go in through Accessibility leaves the clipboard
  /// alone; if that is declined after all, the fallback takes its snapshot then.
  func prepareClipboard(for target: FrontmostApp?) {
    guard config.restoreClipboard, !isHeadless, !insertsDirectly(into: target) else { return }
    // A stale activation can only defer the snapshot. Delivery always waits for it.
    if frontmostApps.current?.processIdentifier == target?.processIdentifier { clipboard.prepare() }
  }

  private func insertsDirectly(into target: FrontmostApp?) -> Bool {
    hot.axInjectionEnabled && !isHeadless
      && !AXTextInjector.isExcluded(bundleID: target?.bundleIdentifier)
  }

  /// Any thread. Whether text may go into another app at this instant, whichever one is in front.
  private var mayDeliver: Bool {
    !isStopping && !isSecureInputActive() && isAccessibilityTrusted()
  }

  private func handleKeyUp(finish: String = "release", eventTime: TimeInterval? = nil) {
    hotkeyManager?.resetToggle()
    // Capture the physical release instant before anything else - this becomes the true
    // start of "Total Key-Up -> Paste" latency measurement.
    let handlerTime = ProcessInfo.processInfo.systemUptime
    let keyUpTime = eventTime.flatMap { $0 > 0 && $0 <= handlerTime ? $0 : nil } ?? handlerTime

    if capturePending {
      capturePending = false
      captureGeneration &+= 1
      cancelStartingNotice()
      audioCapture.cancelPendingReadiness()
      feedback.hide()
      scheduleMicIdleRelease()
      return
    }

    // A release whose press never started a capture (refused by a key-down gate) must
    // not run the pipeline - there is nothing to stop, only stale state to misread.
    guard captureActive else { return }
    // Locked: letting go is the whole point. Nothing happens until the next press.
    if turnLocked { return }
    captureActive = false
    let context = pendingTurn.finishing(
      finish, releaseUptime: keyUpTime,
      // The wall clock at the release itself: shift now back by the time the event waited.
      keyUpEpoch: Date().timeIntervalSince1970 - (handlerTime - keyUpTime),
      eventQueueMs: (handlerTime - keyUpTime) * 1000)
    lockWorkItem?.cancel()
    lockWorkItem = nil
    lockLimitWorkItem?.cancel()
    lockLimitWorkItem = nil
    sessionLimitWorkItem?.cancel()
    sessionLimitWorkItem = nil

    // A press this soon after the release is a bounce, not a cancel (audit F11).
    lastKeyUpTime = handlerTime

    // The turn is busy from this instant, not from when the pipeline finishes draining:
    // stopRecording runs for up to POST_ROLL_MAX_MS, and a re-press inside that window must
    // be refused by handleKeyDown's isProcessing guard, or it would clear/reuse the very
    // buffers being finalized. Every pipeline exit path clears this.
    processingLock.lock()
    isProcessing = true
    processingLock.unlock()

    // Flip the HUD to "processing" on the next main queue pass and hand the rest of the turn
    // to sessionQueue right away.
    DispatchQueue.main.async { [weak self] in
      self?.feedback.showProcessing()
    }

    sessionQueue.async { [weak self] in
      self?.finalizeTurn(context)
    }
  }

  // Main thread. Scheduled at key-down; a normal release cancels it. Firing means the user
  // is still holding HOLD_TO_LOCK seconds in: lock the turn so they can let go.
  private func armHoldToLock() {
    lockWorkItem?.cancel()
    lockWorkItem = nil
    guard let lockAfter = holdToLockInterval else { return }
    let item = DispatchWorkItem { [weak self] in
      guard let self = self, self.captureActive, !self.turnLocked else { return }
      self.lockWorkItem = nil
      self.turnLocked = true
      Log.info(
        "LOCK",
        "Turn locked after \(String(format: "%g", lockAfter))s hold - release the key; press it again to finish."
      )
      if self.hot.soundFeedback {
        let scale: Float =
          AudioDucker.shared.isDucked ? Float(1.0 / max(0.15, self.config.duckFraction)) : 1.0
        SoundManager.playLockSound(volumeScale: scale)
      }
      self.feedback.showLocked()
      self.scheduleLockLimit()
    }
    lockWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + lockAfter, execute: item)
  }

  /// The one failure that is not a fault: the clip held no speech. The store maps it to a
  /// calmer menu-bar state than a real error.
  public static let noSpeechMessage = "No speech detected"

  /// Margin kept before the live session limit so the final audio and end signals
  /// still land inside the session.
  static let sessionLimitMargin = 15.0

  // Main thread. Scheduled at capture start in every shortcut mode: the live service
  // ends a session at ten minutes, so a turn must finish before the current session
  // does, whatever LOCK_LIMIT says. The REST route is the fallback for every turn and its
  // inline request carries about eight minutes of audio, so the bound is the smaller of the
  // live session and that cap; a locked turn is never left uncapped (audit F33).
  private func armSessionLimit() {
    sessionLimitWorkItem?.cancel()
    sessionLimitWorkItem = nil
    let remaining = liveClient?.sessionRemainingSeconds ?? GeminiLiveClient.sessionLimitSeconds
    let limit =
      max(5.0, min(remaining, GeminiRestClient.maxInlineAudioSeconds) - Self.sessionLimitMargin)
    let item = DispatchWorkItem { [weak self] in
      guard let self = self, self.captureActive else { return }
      self.sessionLimitWorkItem = nil
      Log.warn(
        "LIMIT",
        "Dictation reached the maximum recording length after \(String(format: "%.0f", limit))s - finishing it now."
      )
      self.turnLocked = false
      self.handleKeyUp(finish: "session_limit")
      self.announceLimitReached()
    }
    sessionLimitWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: item)
  }

  // Main thread. A locked turn with nobody coming back to finish it is an open mic billing
  // audio tokens; LOCK_LIMIT finishes it the way the next press would have.
  private func scheduleLockLimit() {
    lockLimitWorkItem?.cancel()
    lockLimitWorkItem = nil
    guard config.lockLimitSec > 0 else { return }
    let item = DispatchWorkItem { [weak self] in
      guard let self = self, self.turnLocked else { return }
      self.lockLimitWorkItem = nil
      Log.warn(
        "LOCK",
        "Locked turn reached LOCK_LIMIT (\(String(format: "%g", self.config.lockLimitSec))s) - finishing it now."
      )
      self.turnLocked = false
      self.handleKeyUp(finish: "lock_limit")
      self.announceLimitReached()
    }
    lockLimitWorkItem = item
    DispatchQueue.main.asyncAfter(deadline: .now() + config.lockLimitSec, execute: item)
  }

  /// Main thread. A limit ended the turn without the user asking for it, so say so in the
  /// HUD instead of only in the log (audit F06). handleKeyUp hops its own showProcessing to
  /// main first, so this async lands after it and reads as a note on the processing state.
  /// Nothing is said when handleKeyUp found no turn to finish.
  private func announceLimitReached() {
    processingLock.lock()
    let busy = isProcessing
    processingLock.unlock()
    guard busy else { return }
    DispatchQueue.main.async { [weak self] in
      self?.feedback.showProcessingStatus("Time limit reached, finishing")
    }
  }

  /// sessionQueue-only. Publishes the turn, then lets the capture finish on its own queue. The
  /// turn is published first so that a cancel, which is queued behind this, always finds it.
  func finalizeTurn(_ context: TurnContext) {
    guard !isStopping else { return }
    let startTime = ProcessInfo.processInfo.systemUptime
    turn = context
    evidence = TurnEvidence()
    finalizing = true
    cancelledWhileFinalizing = false
    // A cancel can arrive before finishTurn, and must not mistake the last turn's result for
    // this one's.
    turnHasResult = false
    turnCopyOnlyRequested = false
    finalizeQueue.async { [weak self] in
      guard let self else { return }
      let capture = self.stopCapture(for: context)
      self.sessionQueue.async { self.finishTurn(capture, startTime: startTime) }
    }
  }

  /// Blocks until the trailing capture ends. Never on main, and only on finalizeQueue outside
  /// tests.
  func stopCapture(for context: TurnContext) -> CapturedAudio {
    let config = context.configuration
    return audioCapture.stopRecording(
      gracePeriodMs: config.postRollMs, minTrailMs: config.postRollMinMs,
      maxTrailMs: config.postRollMaxMs, silenceThresholdDb: config.trailSilenceDb,
      quietMarginDb: config.quietMarginDb)
  }

  /// sessionQueue-only. Takes the finished capture of `turn` and arbitrates the WS-vs-REST turn
  /// lifecycle. With settle() and cancelTurn() it is the only place that mutates currentTurnId,
  /// turnSettled and pendingFallbackTimer. `startTime` is when finalization began.
  func finishTurn(_ capture: CapturedAudio, startTime: TimeInterval) {
    let cancelled = cancelledWhileFinalizing
    finalizing = false
    cancelledWhileFinalizing = false
    guard !isStopping else {
      releaseTurnAudio()
      return
    }
    let config = turn.configuration
    let liveClient = turn.liveClient
    let keyUpTime = turn.releaseUptime
    let pcmData = capture.pcmData
    let duration = capture.duration
    let peakDb = capture.peakDb
    let speechFrames = capture.speechFrames
    noteCaptureFinished(capture)
    // Release acknowledged, before the settle race: on a slow REST fallback there are otherwise
    // seconds of silence between letting go and the commit earcon. It waits for the recording
    // to end, or the post-roll would capture the cue. While the output is ducked the cue's own
    // volume is boosted to compensate.
    if !cancelled && hot.soundFeedback && hot.releaseSound {
      playReleaseSound(
        AudioDucker.shared.isDucked ? Float(1.0 / max(0.15, config.duckFraction)) : 1.0)
    }
    // Discard accidental micro-clicks (< 150ms or < 2KB of real captured audio, ignoring
    // the fixed pre-roll/silence-flush padding that stopRecording always appends).
    let isMicroClick = duration < 0.15 || capture.capturedBytes <= 2000
    // Silent-clip gate: judge the captured audio before spending an API call on it, so
    // room tone never leaves the machine. peakDb/speechFrames were accumulated inline
    // during capture (peak = dead-room test; speech-frame count = room tone whose peak is
    // spiked by the hotkey's own click) - nothing rescans the clip on this critical path.
    // A clip that was never measured (nil peak) counts as silent, so it stays on the machine.
    let isSilentClip =
      peakDb.map { $0 < silentClipPeakDb || speechFrames <= silentClipMaxSpeechFrames } ?? true
    let hasSpeech = !cancelled && !capture.interrupted && !isMicroClick && !isSilentClip
    DispatchQueue.main.async { [weak self] in
      self?.releaseOnDemandMicrophone(holdAfterSpeech: hasSpeech)
    }
    // Mic capture for this turn is over and every pipeline exit path passes this point -
    // one restore site instead of one per abandoned-turn/settle branch. The pending-duck
    // cancel hops to main (its owning thread); the item's captureActive guard covers the
    // window until the hop lands.
    if config.duckAudio {
      DispatchQueue.main.async { [weak self] in
        self?.pendingDuckItem?.cancel()
        self?.pendingDuckItem = nil
      }
      AudioDucker.shared.restore()
    }
    evidence.peakDb = peakDb
    evidence.speechFrames = speechFrames
    evidence.audioSeconds = duration
    evidence.captureFinalizeMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1000
    if cancelled {
      // cancelTurn already told the user and abandoned the live turn. The buffers are free now.
      recordCancelledTurn(audioSeconds: duration)
      releaseTurnAudio()
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()
      DispatchQueue.main.async { [weak self] in self?.scheduleMicIdleRelease() }
      return
    }
    if capture.interrupted {
      currentTurnId &+= 1
      turnSettled = false
      settle(
        turnId: currentTurnId, route: "microphone",
        outcome: .failure(
          NSError(
            domain: "Tok.Microphone", code: 1,
            userInfo: [
              NSLocalizedDescriptionKey: "Microphone interrupted. Nothing pasted. Try again."
            ])))
      return
    }

    // isProcessing was set at key-up, so every abandoned-turn exit clears it.
    guard !isMicroClick else {
      liveClient?.abandonTurn()
      Log.warn(
        "INPUT",
        "Ignored short click (\(String(format: "%.0f", duration * 1000.0))ms). Hold key while speaking."
      )
      releaseTurnAudio()
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()
      scheduleRejectedTurnUI { [weak self] in
        self?.feedback.hide()
        self?.scheduleMicIdleRelease()
      }
      return
    }

    // Abandons the turn the same way the micro-click guard above does (isProcessing
    // cleared, the WS turn never committed).
    if isSilentClip {
      let peak = peakDb.map { String(format: "%.1f dBFS", $0) } ?? "not measured"
      Log.warn(
        "INPUT",
        "No speech detected in clip (peak \(peak), \(speechFrames) speech frames) - skipping API call."
      )
      liveClient?.abandonTurn()
      noteNoSpeechTurn()
      recordTurn(
        TurnRecord(
          outcome: "empty",
          text: nil,
          charCount: 0,
          wordCount: 0,
          transport: nil,
          model: nil,
          isLiveRoute: nil,
          fallbackReason: nil,
          audioSeconds: duration,
          firstTokenMs: nil,
          roundtripMs: nil,
          captureFinalizeMs: nil,
          injectMs: nil,
          totalMs: nil,
          injected: nil,
          inputTokens: nil,
          outputTokens: nil,
          tokensMetered: nil,
          costUSD: nil,
          languageCodes: config.languageCodes.joined(separator: ","),
          smartMode: config.smartTranscription,
          vadMode: config.vadMode,
          error: nil,
          appBundleId: turn.target?.bundleIdentifier,
          appName: turn.target?.name,
          inputDevice: turn.inputDevice,
          inputTransport: turn.inputTransport,
          peakDb: peakDb,
          speechFrames: speechFrames,
          finishMode: turn.finishMode,
          eventQueueMs: turn.eventQueueMs
        ))
      releaseTurnAudio()
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()
      scheduleRejectedTurnUI { [weak self] in
        self?.feedback.showError(message: Self.noSpeechMessage)
        self?.scheduleMicIdleRelease()
      }
      return
    }

    // isProcessing was already set at key-up (before the post-roll drain, so a re-press
    // during the drain can't start a capture over these buffers).
    currentTurnId += 1
    let turnId = currentTurnId
    turnSettled = false
    restAttemptStart = nil
    turnRestAudio = nil
    // New turn: no route has answered or failed yet (audit F21).
    wsCommitInFlight = false
    wsTerminal = false
    restTerminal = false
    lastRestError = nil
    restReturnedEmpty = false
    restResent = false
    turnHasResult = false
    turnCopyOnlyRequested = false
    let budget = TurnDeadline.budget(fallbackTimeout: config.restFallbackTimeout)
    let deadline = DispatchWorkItem { [weak self] in
      self?.settleAtDeadline(turnId: turnId, duration: duration)
    }
    pendingTurnDeadline = deadline
    sessionQueue.asyncAfter(
      deadline: .now()
        + TurnDeadline.remaining(
          budget: budget, elapsed: ProcessInfo.processInfo.systemUptime - keyUpTime),
      execute: deadline)

    // Progress after the first beat: a single "Finishing" for the whole budget reads as a
    // hang (audit F09). sessionQueue-only, like every other per-turn timer; settle() cancels it.
    pendingProgressNotice?.cancel()
    let progressNotice = DispatchWorkItem { [weak self] in
      guard let self = self, self.currentTurnId == turnId, !self.turnSettled else { return }
      self.pendingProgressNotice = nil
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showProcessingStatus("Still working")
      }
    }
    pendingProgressNotice = progressNotice
    sessionQueue.asyncAfter(deadline: .now() + 1.5, execute: progressNotice)

    Log.info(
      "AUDIO",
      "Captured \(String(format: "%.2fs", duration)) audio (\(capture.chunkCount) chunks, \(String(format: "%.1f", Double(pcmData.count)/1024.0)) KB). Committing turn..."
    )

    let commitDispatchTime = ProcessInfo.processInfo.systemUptime
    let captureFinalizeMs = (commitDispatchTime - startTime) * 1000.0

    // Strategy: Try Live WebSocket first; if not ready or on error, fallback seamlessly to REST
    if config.enableLiveWebSocket, let liveClient, liveClient.canCommitTurn {
      let commitStartTime = commitDispatchTime
      let dynamicTimeout = max(0.1, config.restFallbackTimeout)

      let fallbackTimer = DispatchWorkItem { [weak self] in
        guard let self = self else { return }
        guard self.currentTurnId == turnId, !self.turnSettled else { return }
        self.pendingFallbackTimer = nil
        let reason = "WebSocket Settlement Timeout (> \(String(format: "%.1f", dynamicTimeout))s)"
        Log.warn("WS", "\(reason); executing REST fallback (hedge - WS may still land first)...")
        self.executeRestFallback(
          turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
          captureFinalizeMs: captureFinalizeMs, reason: reason, backupRoute: true)
      }
      pendingFallbackTimer = fallbackTimer
      sessionQueue.asyncAfter(deadline: .now() + dynamicTimeout, execute: fallbackTimer)
      wsCommitInFlight = true

      // Read before the commit, which can itself produce the first text.
      let liveIsSilent = duration >= 2.0 && !liveClient.hasReceivedTokens
      liveClient.commitTurn { [weak self] result in
        guard let self = self else { return }
        self.sessionQueue.async {
          guard self.currentTurnId == turnId, !self.turnSettled else { return }
          switch result {
          case .success(let payload):
            let roundtripMs = (ProcessInfo.processInfo.systemUptime - commitStartTime) * 1000.0
            let usage = liveClient.lastTurnUsage
            self.evidence.settlePath = liveClient.lastSettlePath
            self.evidence.firstInterimMs = liveClient.lastTurnFirstInterimMs
            self.settle(
              turnId: turnId, route: "WS",
              outcome: .success(
                text: payload.text,
                transport: "Live WebSocket (\(config.geminiLiveModel))",
                firstTokenMs: payload.firstTokenMs,
                roundtripMs: roundtripMs,
                audioDuration: duration,
                keyUpTime: keyUpTime,
                captureFinalizeMs: captureFinalizeMs,
                fallbackReason: nil,
                isLiveRoute: true,
                inputTokens: usage?.inputTokens,
                outputTokens: usage?.outputTokens
              ))

          case .failure(let error):
            guard self.currentTurnId == turnId, !self.turnSettled else { return }
            // The live route is done for this turn either way (audit F21).
            self.wsTerminal = true
            // REST already failed and was kept waiting for this result, so no route is
            // left: the live error is the turn's error (audit F21).
            if self.restTerminal {
              // settle() abandons the live turn only for non-WS routes, so do it here:
              // abandonTurn is idempotent and leaves no half-open turn on the client.
              liveClient.abandonTurn()
              guard self.restReturnedEmpty else {
                self.settle(turnId: turnId, route: "WS", outcome: .failure(error))
                return
              }
              // REST heard nothing and the live route adds no text. A second opinion is only
              // worth a request when the live route broke, not when it heard nothing either.
              let failure = error as NSError
              if !(failure.domain == "Tok" && failure.code == -2),
                self.shouldResendEmptyRest(duration: duration)
              {
                self.executeRestFallback(
                  turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
                  captureFinalizeMs: captureFinalizeMs,
                  reason: "Empty backup transcript after a live failure", isRetry: true,
                  backupRoute: true)
              } else {
                self.settle(turnId: turnId, route: "WS", outcome: .empty(audioDuration: duration))
              }
              return
            }
            // If the hedge timer already fired, a REST call for this turn is in flight
            // (pendingFallbackTimer was nilled when it ran) - don't launch a duplicate.
            guard self.pendingFallbackTimer != nil else {
              Log.debug("SESSION", "WS failed for turn #\(turnId); hedge REST already in flight.")
              return
            }
            // "No speech recognized" (code -2) is not a transport failure: the live
            // STT model processed the whole clip (manual VAD) and heard nothing. When
            // the clip's own energy profile agrees, settle empty instead of handing
            // room tone to the REST model, which hallucinates text from silence.
            let nsError = error as NSError
            if nsError.domain == "Tok", nsError.code == -2,
              speechFrames < self.wsNoSpeechTrustFrames
            {
              Log.warn(
                "WS",
                "No speech recognized (\(speechFrames) speech frames in clip); settling empty - REST fallback suppressed."
              )
              self.evidence.settlePath = liveClient.lastSettlePath
              self.evidence.firstInterimMs = liveClient.lastTurnFirstInterimMs
              self.settle(turnId: turnId, route: "WS", outcome: .empty(audioDuration: duration))
              return
            }
            // WS gave a definitive answer (an error); the hedge timer no longer needs
            // to fire a second, redundant REST call.
            self.pendingFallbackTimer?.cancel()
            self.pendingFallbackTimer = nil
            let reason = "WebSocket Disconnected / Error (\(error.localizedDescription))"
            Log.warn("WS", "\(reason). Falling back to REST...")
            self.executeRestFallback(
              turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
              captureFinalizeMs: captureFinalizeMs, reason: reason, backupRoute: true)
          }
        }
      }

      // A hold of two seconds or more that produced no interim text means the live route
      // is not transcribing: start REST now rather than paying the fallback timeout on top
      // of a long clip (audit F22). Cancelling the timer keeps this from being doubled; the
      // two routes still race, and settle() takes the first result. It follows the commit so
      // that encoding a long clip never delays the live route's end signals.
      if liveIsSilent {
        pendingFallbackTimer?.cancel()
        pendingFallbackTimer = nil
        let hedgeReason = "No live interim during hold (hedge)"
        Log.warn("WS", "\(hedgeReason); executing REST fallback in parallel...")
        executeRestFallback(
          turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
          captureFinalizeMs: captureFinalizeMs, reason: hedgeReason, backupRoute: true)
      }
    } else {
      // Exclusive REST: discard queued audio before a late handshake can upload it.
      liveClient?.abandonTurn()
      let reason =
        !config.enableLiveWebSocket
        ? "Live WebSockets Disabled in EngineConfiguration"
        : "Live connection not ready or recording incomplete"
      executeRestFallback(
        turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
        captureFinalizeMs: captureFinalizeMs, reason: reason)
    }
  }

  /// Result of a settled turn, handed to settle(). Success carries every field the latency
  /// diagnostic printout needs; failure is the REST-fallback-failed error path.

  // Session-wide usage accumulators, printed on Ctrl+C exit. Guarded by statsLock: written
  // on sessionQueue per turn, read from the main-queue signal handler.
  private let statsLock = NSLock()
  private var sessionTurns = 0
  private var sessionInputTokens = 0
  private var sessionOutputTokens = 0
  private var sessionCostUSD = 0.0
  private var sessionUnknownUsageTurns = 0
  private var sessionUnpricedCleanupCount = 0

  func printSessionUsageSummary() {
    statsLock.lock()
    let turns = sessionTurns
    let inTok = sessionInputTokens
    let outTok = sessionOutputTokens
    let cost = sessionCostUSD
    let unknownUsage = sessionUnknownUsageTurns
    let unpricedCleanup = sessionUnpricedCleanupCount
    statsLock.unlock()
    guard turns > 0 else { return }
    Log.info(
      "USAGE",
      "turns=\(turns) reported_input_tokens=\(inTok) reported_output_tokens=\(outTok) unknown_usage_turns=\(unknownUsage) estimated_known_cost_usd=\(String(format: "%.6f", cost)) unpriced_cleanup_count=\(unpricedCleanup)"
    )
  }

  /// Launches the REST fallback for turnId. Does NOT settle the turn by itself - WS and REST
  /// race, and whichever result reaches settle() first for a still-live turnId wins.
  ///
  /// isRetry marks the one allowed re-send after an empty transcript (model nondeterminism,
  /// not silence - the silent-clip gate already filtered room tone before any call was made).
  ///
  /// backupRoute is true when REST stands in for a live route that stalled or failed, and
  /// false for a configuration that always uses REST - only the former is worth saying in
  /// the HUD (audit F09).
  private func executeRestFallback(
    turnId: UInt64, pcmData: Data, duration: Double, keyUpTime: CFAbsoluteTime,
    captureFinalizeMs: Double, reason: String, isRetry: Bool = false, backupRoute: Bool = false
  ) {
    guard currentTurnId == turnId, !turnSettled else { return }
    // A hedge or fallback REST call was started for this live turn; which route's
    // result actually settles it is decided in settle().
    if backupRoute { evidence.hedgeFired = true }
    if backupRoute, !isRetry {
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showProcessingStatus("Using backup route")
      }
    }
    if isRetry {
      restResent = true
      restTerminal = false
      restReturnedEmpty = false
    }
    if restAttemptStart == nil { restAttemptStart = ProcessInfo.processInfo.systemUptime }
    let restStartTime = restAttemptStart!
    let audio: (data: Data, mimeType: String)
    if let cached = turnRestAudio, cached.turnId == turnId {
      audio = cached.audio
    } else {
      let encodeStart = ProcessInfo.processInfo.systemUptime
      audio = RestAudioEncoder.encode(pcm: pcmData)
      turnRestAudio = (turnId, audio)
      Log.info(
        "REST",
        "payload \(audio.mimeType) \(audio.data.count / 1024) KB from \(pcmData.count / 1024) KB PCM, encode \(String(format: "%.1f", (ProcessInfo.processInfo.systemUptime - encodeStart) * 1000))ms"
      )
    }
    pendingRestRequest = restTranscribe(audio) { [weak self] result in
      guard let self = self else { return }
      self.sessionQueue.async {
        // A turn that already settled, or was superseded, needs neither a result nor a re-send.
        guard self.currentTurnId == turnId, !self.turnSettled else { return }
        switch result {
        case .success(let payload):
          let trimmedText = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
          if trimmedText.isEmpty {
            self.restTerminal = true
            self.restReturnedEmpty = true
            if self.wsRouteViable {
              Log.warn("REST", "Empty transcript; waiting for the live result.")
              return
            }
            if self.shouldResendEmptyRest(duration: duration) {
              Log.warn(
                "REST",
                "Empty transcript for \(String(format: "%.1f", duration))s of audio - re-sending once (model nondeterminism)."
              )
              self.executeRestFallback(
                turnId: turnId, pcmData: pcmData, duration: duration, keyUpTime: keyUpTime,
                captureFinalizeMs: captureFinalizeMs, reason: reason, isRetry: true,
                backupRoute: backupRoute)
              return
            }
          }
          let roundtripMs = (ProcessInfo.processInfo.systemUptime - restStartTime) * 1000.0
          self.settle(
            turnId: turnId, route: "REST",
            outcome: .success(
              text: payload.text,
              transport: "REST API (\(self.turn.configuration.geminiModel))",
              firstTokenMs: 0,
              roundtripMs: roundtripMs,
              audioDuration: duration,
              keyUpTime: keyUpTime,
              captureFinalizeMs: captureFinalizeMs,
              fallbackReason: reason,
              isLiveRoute: false,
              inputTokens: payload.inputTokens,
              outputTokens: payload.outputTokens
            ))

        case .failure(let error):
          self.handleRestFailure(turnId: turnId, error: error)
        }
      }
    }
  }

  /// sessionQueue-only. Whether an empty REST transcript is worth its one re-send. A general
  /// model sometimes returns nothing for real speech; a dedicated transcription model that
  /// returns nothing heard nothing.
  private func shouldResendEmptyRest(duration: Double) -> Bool {
    duration >= 0.6 && !restResent
      && !ModelCapabilities.isDedicatedSTT(turn.configuration.geminiModel)
  }

  /// sessionQueue-only. The turn's budget ran out. An empty REST transcript with no error is
  /// the answer the turn has, and a REST error already recorded says more than "deadline
  /// exceeded" does, so either is what the user sees (audit F21).
  func settleAtDeadline(turnId: UInt64, duration: Double) {
    if restReturnedEmpty, lastRestError == nil {
      settle(turnId: turnId, route: "deadline", outcome: .empty(audioDuration: duration))
      return
    }
    let error =
      lastRestError
      ?? NSError(
        domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
        userInfo: [NSLocalizedDescriptionKey: "Dictation deadline exceeded; nothing pasted."])
    settle(turnId: turnId, route: "deadline", outcome: .failure(error))
  }

  /// sessionQueue-only. Applies a REST failure to the turn arbiter. A hedge that fails while
  /// the live commit is still in flight must leave the turn alive: the live result, or the
  /// turn deadline, settles it instead of throwing away a viable dictation (audit F21).
  func handleRestFailure(turnId: UInt64, error: Error) {
    guard currentTurnId == turnId, !turnSettled else { return }
    restTerminal = true
    lastRestError = error
    guard Self.shouldSettleOnRestFailure(wsViable: wsRouteViable) else {
      Log.warn("REST", "REST failed; waiting for the live result: \(error.localizedDescription)")
      return
    }
    settle(turnId: turnId, route: "REST", outcome: .failure(error))
  }

  /// sessionQueue-only. True while the live route can still answer the current turn: the
  /// commit was issued and has not failed.
  var wsRouteViable: Bool {
    turn.configuration.enableLiveWebSocket && turn.liveClient != nil && wsCommitInFlight
      && !wsTerminal
  }

  /// The whole of the F21 decision, kept pure so the regression test does not need a
  /// network turn: a REST failure ends the turn only when no live result can arrive.
  static func shouldSettleOnRestFailure(wsViable: Bool) -> Bool { !wsViable }

  /// sessionQueue-only. Tracks consecutive no-speech turns; three in a row with the mic
  /// permission missing is a revoked-permission signature, not a quiet room.
  private func noteNoSpeechTurn() {
    consecutiveNoSpeechTurns += 1
    guard consecutiveNoSpeechTurns == 3 else { return }
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
      Log.error(
        "MIC",
        "Microphone access is unavailable. Enable Tok in System Settings > Privacy & Security > Microphone."
      )
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showError(message: "Microphone access lost. Check System Settings.")
      }
    } else {
      Log.warn(
        "MIC",
        "3 consecutive no-speech turns - if you were speaking, check the selected input device (System Settings > Sound > Input)."
      )
    }
  }

  /// Short, human error text for the HUD; falls back to nil for errors with no better
  /// wording than their own description.
  private static func friendlyFailureMessage(_ error: Error) -> String? {
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      switch ns.code {
      case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
        NSURLErrorDataNotAllowed:
        return "No internet connection. Nothing pasted."
      case NSURLErrorTimedOut:
        return "Network timeout. Nothing pasted."
      case NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
        return "Can't reach Gemini. Nothing pasted."
      case NSURLErrorSecureConnectionFailed:
        return "Secure connection failed. Nothing pasted."
      default:
        return nil
      }
    }
    if ns.domain == "GeminiAPI" {
      // RESTResponse constructs these descriptions without remote response text.
      return ns.localizedDescription
    }
    return nil
  }

  /// The sole place a live turn's result reaches handleTranscribedText or the error path.
  /// Runs only on sessionQueue. A result for a turnId that isn't current, or one that arrives
  /// after the turn already settled, is a loser of the WS/REST hedge race and is dropped.
  func settle(turnId: UInt64, route: String, outcome: TurnOutcome) {
    guard !isStopping else { return }
    guard turnId == currentTurnId, !turnSettled else {
      Log.debug("SESSION", "Stale result for turn #\(turnId) ignored (\(route))")
      return
    }
    turnSettled = true
    let config = turn.configuration
    let liveClient = turn.liveClient
    // Connection state, hedge, and round-trip split: read here, before any of this
    // function's own cleanup (abandonTurn, below) can itself rotate the socket and taint
    // reconnected_during_turn with a reconnect that settle() caused rather than one the
    // turn actually raced against.
    evidence.reconnectedDuringTurn = liveClient?.lastConnectionChangedDuringTurn
    let roundTrip = liveClient?.lastRoundTrip
    evidence.commitToLastSendMs = roundTrip?.lastSendMs
    evidence.commitToFirstMsgMs = roundTrip?.firstMsgMs
    evidence.commitToFinalMs = roundTrip?.finalMs
    evidence.commitToTurnCompleteMs = roundTrip?.turnCompleteMs
    // hedge_winner names whichever route's result actually reaches settle(); it is NULL
    // whenever no hedge or fallback REST call was ever started for this turn.
    evidence.hedgeWinner =
      evidence.hedgeFired ? (route == "WS" ? "ws" : (route == "REST" ? "rest" : nil)) : nil
    pendingTurnDeadline?.cancel()
    pendingTurnDeadline = nil
    pendingRestRequest?.cancel()
    pendingRestRequest = nil
    if route != "WS" { liveClient?.abandonTurn() }
    pendingFallbackTimer?.cancel()
    pendingFallbackTimer = nil
    pendingProgressNotice?.cancel()
    pendingProgressNotice = nil
    releaseTurnAudio()

    switch outcome {
    case .success(
      let text, let transport, let firstTokenMs, let roundtripMs, let audioDuration, let keyUpTime,
      let captureFinalizeMs, let fallbackReason, let isLiveRoute, let inputTokens, let outputTokens):
      consecutiveNoSpeechTurns = 0
      turnHasResult = true
      postProcessingStage.process(
        text: text, configuration: config, appName: turn.target?.name,
        appBundleId: turn.target?.bundleIdentifier
      ) { [weak self] processed in
        guard let self, !self.isStopping, turnId == self.currentTurnId else { return }
        self.handleTranscribedText(
          processed.text, transport: transport, firstTokenMs: firstTokenMs,
          roundtripMs: roundtripMs, audioDuration: audioDuration, totalStartTime: keyUpTime,
          captureFinalizeMs: captureFinalizeMs, fallbackReason: fallbackReason,
          isLiveRoute: isLiveRoute, inputTokens: inputTokens, outputTokens: outputTokens,
          postProcessing: processed.metrics)
      }
      return

    case .empty(let audioDuration):
      noteNoSpeechTurn()
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showError(message: Self.noSpeechMessage)
      }
      recordTurn(
        TurnRecord(
          outcome: "empty",
          text: nil,
          charCount: 0,
          wordCount: 0,
          transport: route,
          model: nil,
          isLiveRoute: nil,
          fallbackReason: nil,
          audioSeconds: audioDuration,
          firstTokenMs: nil,
          roundtripMs: nil,
          captureFinalizeMs: evidence.captureFinalizeMs,
          injectMs: nil,
          totalMs: (ProcessInfo.processInfo.systemUptime - turn.releaseUptime) * 1000,
          injected: nil,
          inputTokens: nil,
          outputTokens: nil,
          tokensMetered: nil,
          costUSD: nil,
          languageCodes: config.languageCodes.joined(separator: ","),
          smartMode: config.smartTranscription,
          vadMode: config.vadMode,
          error: nil,
          appBundleId: turn.target?.bundleIdentifier,
          appName: turn.target?.name,
          inputDevice: turn.inputDevice,
          inputTransport: turn.inputTransport,
          peakDb: evidence.peakDb,
          speechFrames: evidence.speechFrames,
          settlePath: evidence.settlePath,
          finishMode: turn.finishMode,
          eventQueueMs: turn.eventQueueMs,
          reconnectedDuringTurn: evidence.reconnectedDuringTurn,
          hedgeFired: evidence.hedgeFired,
          hedgeWinner: evidence.hedgeWinner,
          commitToLastSendMs: evidence.commitToLastSendMs,
          commitToFirstMsgMs: evidence.commitToFirstMsgMs,
          commitToFinalMs: evidence.commitToFinalMs,
          commitToTurnCompleteMs: evidence.commitToTurnCompleteMs
        ))
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()

    case .failure(let error):
      Log.error(
        route == "microphone" ? "MIC" : "TRANSCRIBE", "Turn failed: \(error.localizedDescription)")
      if hot.soundFeedback { SoundManager.playErrorSound() }
      let hudMessage =
        (error as NSError).domain == "Tok.Microphone"
        ? "Microphone interrupted. Try again."
        : Self.friendlyFailureMessage(error) ?? "Transcription failed. Nothing pasted."
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showError(message: hudMessage)
      }
      recordTurn(
        TurnRecord(
          outcome: "error",
          text: nil,
          charCount: 0,
          wordCount: 0,
          transport: route,
          model: nil,
          isLiveRoute: nil,
          fallbackReason: nil,
          audioSeconds: nil,
          firstTokenMs: nil,
          roundtripMs: nil,
          captureFinalizeMs: evidence.captureFinalizeMs,
          injectMs: nil,
          totalMs: (ProcessInfo.processInfo.systemUptime - turn.releaseUptime) * 1000,
          injected: nil,
          inputTokens: nil,
          outputTokens: nil,
          tokensMetered: nil,
          costUSD: nil,
          languageCodes: config.languageCodes.joined(separator: ","),
          smartMode: config.smartTranscription,
          vadMode: config.vadMode,
          error: error.localizedDescription,
          appBundleId: turn.target?.bundleIdentifier,
          appName: turn.target?.name,
          inputDevice: turn.inputDevice,
          inputTransport: turn.inputTransport,
          peakDb: evidence.peakDb,
          speechFrames: evidence.speechFrames,
          settlePath: evidence.settlePath,
          finishMode: turn.finishMode,
          eventQueueMs: turn.eventQueueMs,
          reconnectedDuringTurn: evidence.reconnectedDuringTurn,
          hedgeFired: evidence.hedgeFired,
          hedgeWinner: evidence.hedgeWinner,
          commitToLastSendMs: evidence.commitToLastSendMs,
          commitToFirstMsgMs: evidence.commitToFirstMsgMs,
          commitToFinalMs: evidence.commitToFinalMs,
          commitToTurnCompleteMs: evidence.commitToTurnCompleteMs
        ))
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()
    }

    // Turn finished either way: start the mic idle countdown.
    DispatchQueue.main.async { [weak self] in
      self?.scheduleMicIdleRelease()
    }
  }

  /// Runs on sessionQueue (called only from settle). isProcessing is cleared here at the end,
  /// which is now a sessionQueue-only write.
  private func handleTranscribedText(
    _ rawText: String,
    transport: String,
    firstTokenMs: Double,
    roundtripMs: Double,
    audioDuration: Double,
    totalStartTime: CFAbsoluteTime,
    captureFinalizeMs: Double,
    fallbackReason: String? = nil,
    isLiveRoute: Bool = true,
    inputTokens: Int? = nil,
    outputTokens: Int? = nil,
    clipboardReadiness: ClipboardReadiness? = nil,
    // Set once Accessibility declined this text: how long the attempt took. It is never retried.
    declinedInsertMs: Double? = nil,
    postProcessing: PostProcessingMetrics = .off
  ) {
    guard !isStopping else { return }
    // The clipboard wait below leaves sessionQueue for up to 150 ms. A cancel that lands in
    // that window retires the turn id, and the re-entry must see it: otherwise the cancel
    // row is written and the text is pasted anyway (audit F11).
    let turnId = currentTurnId
    let config = turn.configuration
    let targetPID = turn.target?.processIdentifier
    let insertDirectly = declinedInsertMs == nil && insertsDirectly(into: turn.target)
    // Starts over for the clipboard route, so every check runs again, focus included.
    // Takes the engine as an argument so the clipboard wait below does not keep it alive.
    func resume(
      _ engine: DictationEngine, snapshotReady: ClipboardReadiness, declinedInsertMs: Double?
    ) {
      engine.handleTranscribedText(
        rawText, transport: transport,
        firstTokenMs: firstTokenMs, roundtripMs: roundtripMs,
        audioDuration: audioDuration, totalStartTime: totalStartTime,
        captureFinalizeMs: captureFinalizeMs, fallbackReason: fallbackReason,
        isLiveRoute: isLiveRoute, inputTokens: inputTokens, outputTokens: outputTokens,
        clipboardReadiness: snapshotReady,
        declinedInsertMs: declinedInsertMs, postProcessing: postProcessing)
    }
    // Leaves sessionQueue and comes back here with the snapshot.
    func resumeWithPreparedClipboard(declinedInsertMs: Double?) {
      clipboard.awaitPrepared { [weak self] ready in
        guard let self = self else { return }
        self.sessionQueue.async {
          guard self.currentTurnId == turnId, !self.isStopping else {
            Log.debug("SESSION", "Turn #\(turnId) retired during the clipboard wait; not pasting.")
            return
          }
          resume(self, snapshotReady: ready, declinedInsertMs: declinedInsertMs)
        }
      }
    }
    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      Log.warn("AI", "Received empty transcription from Gemini.")
      DispatchQueue.main.async { [weak self] in
        self?.feedback.showError(message: Self.noSpeechMessage)
      }
      recordTurn(
        TurnRecord(
          outcome: "empty",
          text: nil,
          charCount: 0,
          wordCount: 0,
          transport: transport,
          model: isLiveRoute ? config.geminiLiveModel : config.geminiModel,
          isLiveRoute: isLiveRoute,
          fallbackReason: fallbackReason,
          audioSeconds: audioDuration,
          firstTokenMs: firstTokenMs > 0 ? firstTokenMs : nil,
          roundtripMs: roundtripMs,
          captureFinalizeMs: captureFinalizeMs,
          injectMs: nil,
          totalMs: nil,
          injected: nil,
          inputTokens: nil,
          outputTokens: nil,
          tokensMetered: nil,
          costUSD: nil,
          languageCodes: config.languageCodes.joined(separator: ","),
          smartMode: config.smartTranscription,
          vadMode: config.vadMode,
          error: nil,
          appBundleId: turn.target?.bundleIdentifier,
          appName: turn.target?.name,
          inputDevice: turn.inputDevice,
          inputTransport: turn.inputTransport,
          peakDb: evidence.peakDb,
          speechFrames: evidence.speechFrames,
          settlePath: evidence.settlePath,
          finishMode: turn.finishMode,
          eventQueueMs: turn.eventQueueMs,
          reconnectedDuringTurn: evidence.reconnectedDuringTurn,
          hedgeFired: evidence.hedgeFired,
          hedgeWinner: evidence.hedgeWinner,
          commitToLastSendMs: evidence.commitToLastSendMs,
          commitToFirstMsgMs: evidence.commitToFirstMsgMs,
          commitToFinalMs: evidence.commitToFinalMs,
          commitToTurnCompleteMs: evidence.commitToTurnCompleteMs
        ))
      processingLock.lock()
      isProcessing = false
      processingLock.unlock()
      DispatchQueue.main.async { [weak self] in self?.scheduleMicIdleRelease() }
      return
    }
    // Every restorable paste waits for this turn's snapshot, including late AX fallback.
    if config.restoreClipboard, !isHeadless, clipboardReadiness == nil, !insertDirectly {
      resumeWithPreparedClipboard(declinedInsertMs: declinedInsertMs)
      return
    }

    // Deterministic wrong->right enforcement (client-side guarantee on top of boost bias).
    let text: String
    var replacementRejected = false
    do {
      text = try ReplacementEngine.apply(trimmed, compiled: config.compiledReplacementRules)
    } catch {
      text = trimmed
      replacementRejected = true
    }

    // Active Window Injection: insert or paste, unless secure input is held or the frontmost
    // app changed mid-turn - both downgrade to clipboard-only delivery instead of putting text
    // into the wrong (or a password) field. Auto-restores the previous clipboard after ~1s on
    // the normal paste path.
    let injected: Bool
    let injectMs: Double
    var deliveryError: String?
    // set on downgrade; drives the log message, HUD text and status label
    var copyOnlyReason: String?
    // Accessibility could not say whether the text went in.
    var insertionUnconfirmed = false

    if replacementRejected {
      injected = false
      injectMs = 0
      deliveryError =
        config.historyEnabled
        ? "Vocabulary replacements exceeded safe limits. Original text saved in History."
        : "Vocabulary replacements exceeded safe limits. Nothing pasted. Review Vocabulary."
      Log.warn("VOCAB", "Replacement budget exceeded; no text was pasted.")
    } else if case .sink(let deliver) = delivery {
      // Never the clipboard or a synthesized paste: the harness only needs the text.
      let sinkStart = ProcessInfo.processInfo.systemUptime
      deliver(config.trailingSpace ? text + " " : text)
      injectMs = (ProcessInfo.processInfo.systemUptime - sinkStart) * 1000.0
      injected = true
    } else if let clipboardReadiness, clipboardReadiness != .ready {
      // A skipped snapshot must not turn into an irreversible write, even if focus changed.
      injected = false
      injectMs = declinedInsertMs ?? 0
      let reason =
        clipboardReadiness == .timedOut
        ? "Clipboard busy." : "Clipboard item can’t be restored."
      deliveryError =
        reason + (config.historyEnabled ? " Text saved in history." : " Nothing pasted.")
    } else if isSecureInputActive() {
      if config.restoreClipboard, clipboardReadiness == nil {
        resumeWithPreparedClipboard(declinedInsertMs: 0)
        return
      }
      let copyStart = ProcessInfo.processInfo.systemUptime
      if !clipboard.copyOnly(text, config.trailingSpace) {
        deliveryError = "Clipboard write failed. Text not copied."
      }
      injectMs = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000.0
      injected = false
      let holder = SecureInputMonitor.holderName()
      Log.warn("INJECT", "Secure input is held by \(holder ?? "another app") - copied, not pasted.")
      copyOnlyReason = "secure input"
    } else if turnCopyOnlyRequested {
      // Escape landed after the transcript: the user did not want it in this field, but the
      // words are paid for, so they stay on the clipboard.
      if config.restoreClipboard, clipboardReadiness == nil {
        resumeWithPreparedClipboard(declinedInsertMs: 0)
        return
      }
      let copyStart = ProcessInfo.processInfo.systemUptime
      if !clipboard.copyOnly(text, config.trailingSpace) {
        deliveryError = "Clipboard write failed. Text not copied."
      }
      injectMs = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000.0
      injected = false
      Log.info("INJECT", "Cancelled after the transcript arrived - copied, not pasted.")
      copyOnlyReason = "cancelled"
    } else if !isAccessibilityTrusted() {
      // Accessibility revoked while running: the synthesized Cmd+V would be silently
      // dropped by the system, losing the dictation. Copy instead and say why.
      if config.restoreClipboard, clipboardReadiness == nil {
        resumeWithPreparedClipboard(declinedInsertMs: 0)
        return
      }
      let copyStart = ProcessInfo.processInfo.systemUptime
      if !clipboard.copyOnly(text, config.trailingSpace) {
        deliveryError = "Clipboard write failed. Text not copied."
      }
      injectMs = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000.0
      injected = false
      Log.warn(
        "INJECT",
        "Accessibility access is unavailable. Text was copied. Enable Tok in System Settings > Privacy & Security > Accessibility."
      )
      copyOnlyReason = "accessibility revoked"
    } else {
      let frontPID = frontmostApps.verifiedProcessIdentifier()

      if targetPID == nil || targetPID != frontPID {
        if config.restoreClipboard, clipboardReadiness == nil {
          resumeWithPreparedClipboard(declinedInsertMs: 0)
          return
        }
        let copyStart = ProcessInfo.processInfo.systemUptime
        if !clipboard.copyOnly(text, config.trailingSpace) {
          deliveryError = "Clipboard write failed. Text not copied."
        }
        injectMs = (ProcessInfo.processInfo.systemUptime - copyStart) * 1000.0
        injected = false
        Log.warn("INJECT", "Could not verify the original destination. Using copy-only delivery.")
        copyOnlyReason = "focus changed"
      } else {
        let insertStart = ProcessInfo.processInfo.systemUptime
        let direct =
          insertDirectly
          ? directInjector.inject(
            text: TextInjector.payload(for: text, appendSpace: config.trailingSpace) ?? "",
            targetPID: targetPID, bundleID: turn.target?.bundleIdentifier) : nil
        let insertMs = (ProcessInfo.processInfo.systemUptime - insertStart) * 1000.0
        switch direct {
        case .inserted:
          injected = true
          injectMs = insertMs
          Log.debug("INJECT", "Text inserted through Accessibility; clipboard not used.")
          if hot.soundFeedback { SoundManager.playCommitSound() }
        case .indeterminate(let reason):
          // The app may already have the text, so a paste here could put it in twice. Say so and
          // leave the choice to the user.
          injected = false
          injectMs = insertMs
          insertionUnconfirmed = true
          deliveryError =
            config.historyEnabled
            ? "Text may be missing. Check the app before you paste. Text saved in history."
            : "Text may be missing. Check the app before you dictate it again."
          Log.warn("INJECT", "Insertion not confirmed (\(reason.rawValue)); not pasting a copy.")
        case .fallback(let reason):
          // Focus can move during the attempt. Going through the checks again copies the text
          // in that case, where a paste from here would be cancelled and the words lost.
          Log.debug("INJECT", "Accessibility declined the text (\(reason.label)).")
          if config.restoreClipboard {
            resumeWithPreparedClipboard(declinedInsertMs: insertMs)
          } else {
            resume(self, snapshotReady: .ready, declinedInsertMs: insertMs)
          }
          return
        case nil:
          let result = clipboard.paste(
            text, config.restoreClipboard, hot.soundFeedback, config.trailingSpace,
            {
              if self.isStopping { return .cancel }
              return self.mayDeliver && self.frontmostApps.verifiedProcessIdentifier() == targetPID
                ? .paste : .copy
            })
          injected = result.outcome == .dispatched
          injectMs = result.latencyMs + (declinedInsertMs ?? 0)
          switch result.outcome {
          case .dispatched: break
          case .copied:
            copyOnlyReason =
              isSecureInputActive()
              ? "secure input"
              : !isAccessibilityTrusted() ? "accessibility revoked" : "focus changed"
          case .clipboardUnavailable:
            deliveryError =
              config.historyEnabled
              ? "Clipboard busy. Text saved in history." : "Clipboard busy. Text not pasted."
          case .dispatchCancelled: deliveryError = "Destination changed. Text not pasted."
          case .failed: deliveryError = "Paste failed. Text not pasted."
          }
        }
        // Arm the typed-correction read-back only on text delivered to a verified
        // frontmost app; copy-only downgrades never observe anything.
        if injected, config.learnCorrections, let pid = frontPID ?? targetPID {
          let appName =
            turn.target?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? ""
          DispatchQueue.main.async { [weak self] in
            self?.correctionWatcher?.arm(pastedText: text, targetPid: pid, appName: appName)
          }
        }
      }
    }

    if copyOnlyReason != nil, deliveryError == nil, hot.soundFeedback {
      // Text still landed - on the clipboard - so this is a commit, not an error sound.
      SoundManager.playCommitSound()
    }

    let totalElapsedMs = (ProcessInfo.processInfo.systemUptime - totalStartTime) * 1000.0

    let feedbackGeneration = turn.turnID
    DispatchQueue.main.async { [weak self] in
      guard let self = self, self.captureGeneration == feedbackGeneration else { return }
      if let message = deliveryError {
        self.feedback.showError(message: message)
      } else if let reason = copyOnlyReason {
        let message: String
        switch reason {
        case "secure input":
          message = "Copied. Press ⌘V outside the password field."
        case "accessibility revoked":
          message = "Copied. Accessibility access is off. Press ⌘V to paste."
        case "cancelled":
          message = "Cancelled. Copied to clipboard. Press ⌘V to paste."
        default: message = "Copied. Focus changed. Press ⌘V to paste."
        }
        self.feedback.showError(message: message)
      } else {
        self.feedback.showSuccess(text: text)
      }
    }

    // Token usage & cost. API-metered when the server reported both counts; otherwise a
    // deterministic estimate from the documented rates (25 audio tokens/sec + ~1s of
    // pre/post-roll & silence padding also billed; output ~4 chars/token).
    let usageMetered = inputTokens != nil && outputTokens != nil
    let effectiveInputTokens = inputTokens ?? Int((audioDuration + 1.0) * 25.0)
    let effectiveOutputTokens = outputTokens ?? max(1, text.count / 4)
    let turnCostUSD = turn.settings.transcriptionCostUSD(
      inputTokens: effectiveInputTokens, outputTokens: effectiveOutputTokens,
      isLiveRoute: isLiveRoute)
    statsLock.lock()
    sessionTurns += 1
    sessionInputTokens += (inputTokens ?? 0) + (postProcessing.inputTokens ?? 0)
    sessionOutputTokens +=
      (outputTokens ?? 0) + (postProcessing.outputTokens ?? 0)
      + (postProcessing.thinkingTokens ?? 0)
    let cleanupAttempted =
      !["off", "skipped"].contains(postProcessing.status)
      && postProcessing.errorCode != "invalid_configuration"
    if inputTokens == nil || outputTokens == nil
      || (cleanupAttempted
        && (postProcessing.inputTokens == nil || postProcessing.outputTokens == nil))
    {
      sessionUnknownUsageTurns += 1
    }
    if cleanupAttempted && postProcessing.costUSD == nil { sessionUnpricedCleanupCount += 1 }
    sessionCostUSD += turnCostUSD + (postProcessing.costUSD ?? 0)
    statsLock.unlock()

    var record = TurnRecord(
      outcome: deliveryError == nil ? "success" : "delivery_failed",
      text: text,
      charCount: text.count,
      wordCount: WordTokenizer.count(in: text),
      transport: transport,
      model: isLiveRoute ? config.geminiLiveModel : config.geminiModel,
      isLiveRoute: isLiveRoute,
      fallbackReason: fallbackReason,
      audioSeconds: audioDuration,
      firstTokenMs: firstTokenMs > 0 ? firstTokenMs : nil,
      roundtripMs: roundtripMs,
      captureFinalizeMs: captureFinalizeMs,
      injectMs: injectMs,
      totalMs: totalElapsedMs,
      injected: injected,
      inputTokens: inputTokens,
      outputTokens: outputTokens,
      tokensMetered: usageMetered,
      costUSD: postProcessing.costUSD.map { turnCostUSD + $0 },
      languageCodes: config.languageCodes.joined(separator: ","),
      smartMode: config.smartTranscription,
      vadMode: config.vadMode,
      error: deliveryError,
      appBundleId: turn.target?.bundleIdentifier,
      appName: turn.target?.name,
      inputDevice: turn.inputDevice,
      inputTransport: turn.inputTransport,
      peakDb: evidence.peakDb,
      speechFrames: evidence.speechFrames,
      settlePath: evidence.settlePath,
      finishMode: turn.finishMode,
      eventQueueMs: turn.eventQueueMs,
      deliveryOutcome: injected
        ? "dispatched"
        : insertionUnconfirmed ? "unconfirmed" : (deliveryError == nil ? "copied" : "failed"),
      reconnectedDuringTurn: evidence.reconnectedDuringTurn,
      hedgeFired: evidence.hedgeFired,
      hedgeWinner: evidence.hedgeWinner,
      commitToLastSendMs: evidence.commitToLastSendMs,
      commitToFirstMsgMs: evidence.commitToFirstMsgMs,
      commitToFinalMs: evidence.commitToFinalMs,
      commitToTurnCompleteMs: evidence.commitToTurnCompleteMs
    )

    record.postProcessing = postProcessing
    record.transcriptionCostUSD = turnCostUSD
    if postProcessing.status != "off" {
      let message =
        "status=\(postProcessing.status) code=\(postProcessing.errorCode ?? "none") original_used=\(postProcessing.status != "completed")"
      if postProcessing.status == "completed" {
        Log.debug("CLEANUP", message)
      } else {
        Log.warn("CLEANUP", message)
      }
    }
    let readyMs = (ProcessInfo.processInfo.systemUptime - totalStartTime) * 1000
    record.readyMs = readyMs
    recordTurn(record)
    processingLock.lock()
    isProcessing = false
    processingLock.unlock()
    Log.debug("LATENCY", "Key-up to next-turn readiness: \(String(format: "%.1f", readyMs))ms")
    DispatchQueue.main.async { [weak self] in self?.scheduleMicIdleRelease() }
  }

}
