// Copyright 2026 Adhish Thite
// SPDX-License-Identifier: Apache-2.0

import Foundation

final class GeminiLiveClient: NSObject, URLSessionWebSocketDelegate {
  typealias Socket = URLSessionWebSocketTask
  typealias Transcript = (text: String, firstTokenMs: Double, totalMs: Double)
  typealias Completion = (Result<Transcript, Error>) -> Void
  struct PendingWrite {
    let id: UInt64
    let text: String
    var admittedAt: Double
    var inFlight = false
    var isTerminal = false
    var speechPosition: Int?
  }
  /// Socket replaced right after its turn completed, held briefly for trailing usageMetadata.
  struct RetiredSession {
    let task: Socket
    let turnToken: UUID
    var usageMeter: LiveUsageMeter
  }
  /// Pre-connected replacement socket for back-to-back SMART turns. Failures are only logged and
  /// never affect the primary connection, backoff, rejection counts, or connection events.
  struct StandbySession {
    let id: UInt64
    let task: Socket
    let dialedAt: TimeInterval
    var ready = false
    var establishedAt: TimeInterval = 0
    var lastActivityAt: TimeInterval = 0
    var rotationWorkItem: DispatchWorkItem?
    var idleParkWorkItem: DispatchWorkItem?
    /// A live handshake is worth adopting too. Dialing again would add a third socket.
    func canReplacePrimary(at now: TimeInterval) -> Bool {
      ready
        ? now - establishedAt < GeminiLiveClient.sessionRotationSeconds
        : now - dialedAt < GeminiLiveClient.handshakeTimeoutSeconds
    }
  }
  let apiKey: String
  private let model: String
  private let dedicated: Bool
  var webSocketTask: Socket?
  var urlSession: URLSession!
  let lock = NSLock()
  private var connectedState = false
  var readyState = false
  var connectionID: UInt64 = 0
  /// Epoch whose failure was already handled so duplicate callbacks count only once.
  private var failedConnectionID: UInt64?
  var turnID: UInt64 = 0
  var turnOpen = false
  var turnHasAudioGap = false
  var rotateWhenIdle = false
  private var reconnectEnabled = true
  private(set) var parked = false
  /// The current handshake replaces nothing the turn has used, so a commit may queue behind it.
  private var wakingFromPark = false
  /// Set at retirement or shutdown and never cleared. No connect creates a task afterwards.
  private var isShutDown = false
  /// Serializes URLSession task creation with shutdown() invalidation.
  private let taskCreationLock = NSLock()
  let sendQueue = DispatchQueue(label: "com.adhishthite.tok.send", qos: .userInitiated)
  let settleQueue = DispatchQueue(label: "com.adhishthite.tok.settle", qos: .userInteractive)
  var pendingWrites: [PendingWrite] = []
  private var pendingWriteBytes = 0
  private var nextWriteID: UInt64 = 0
  var writeDeadline: DispatchWorkItem?
  /// Identifies the armed deadline. A timer that already fired must not clear its successor.
  private(set) var writeDeadlineToken: UInt64 = 0
  var writeTransport: (Socket, String, @escaping (Error?) -> Void) -> Void = {
    task, text, completion in task.send(.string(text), completionHandler: completion)
  }
  /// Test seam: intercepts connect() and standby pre-connect before opening any network socket.
  var connectTransport: ((Socket, UInt64) -> Void)?
  private static let maxPendingWriteBytes = 256 * 1024
  private static let maxPendingWriteAge = 3.0
  static let sessionLimitSeconds = 600.0
  static let sessionRotationSeconds = 480.0
  static let idleParkSeconds = 130.0
  static let retiredUsageGraceSeconds = 0.75
  static let handshakeTimeoutSeconds = 10.0
  private static let standbyEpochBit: UInt64 = 1 << 63
  private var sessionEstablishedAt: TimeInterval = 0
  private var sessionRotationWorkItem: DispatchWorkItem?
  private(set) var idleParkWorkItem: DispatchWorkItem?
  var lastSocketActivityAt: TimeInterval = 0
  private(set) var retiredSessions: [UInt64: RetiredSession] = [:]
  private(set) var standby: StandbySession?
  private var nextStandbyID: UInt64 = 0
  var pendingConnectReason = "startup"
  // Reusable audio-frame UTF-8 buffer (guards per-chunk Base64 encoding).
  private let audioEncodeLock = NSLock()
  private var audioFrameBuffer: [UInt8] = []
  var isConnected: Bool { lock.withLock { connectedState } }
  var isReady: Bool { lock.withLock { readyState } }
  var socketStateAtKeydown: (state: String, ageMs: Double?) {
    lock.withLock {
      if readyState { return ("ready", (uptime - sessionEstablishedAt) * 1000.0) }
      if webSocketTask != nil { return ("connecting", nil) }
      return (parked ? "parked" : "closed", nil)
    }
  }
  var lastConnectionChangedDuringTurn: Bool { lock.withLock { state.changed } }
  var lastRoundTrip:
    (lastSendMs: Double?, firstMsgMs: Double?, finalMs: Double?, turnCompleteMs: Double?)
  { lock.withLock { (state.lastSend, state.firstMessage, state.final, state.complete) } }
  var sessionRemainingSeconds: Double? {
    lock.withLock {
      guard readyState, sessionEstablishedAt > 0 else { return nil }
      return Self.sessionLimitSeconds - (uptime - sessionEstablishedAt)
    }
  }
  var canCommitTurn: Bool { lock.withLock { canCommitLocked } }
  private var canCommitLocked: Bool {
    turnOpen && !turnHasAudioGap && (readyState || (wakingFromPark && !pendingWrites.isEmpty))
  }
  // SMART transcription carries session context across turns; only a new connection clears it.
  var sessionUsedBySmartTurn = false
  var sessionCommittedTranscript = ""
  var turnLastCumulativeServerFinal: String?
  var currentTurnText = ""
  var committedTranscript = ""
  var interimTranscript = ""
  private var modelTranscript = ""
  var turnCommitTime: CFAbsoluteTime = 0
  var usageMeter = LiveUsageMeter()
  var lastTurnUsage: LiveTokenUsage? {
    lock.withLock { hasFiredTurnCompletion ? state.completedUsage : usageMeter.turnUsage }
  }
  var lastTurnFirstInterimMs: Double? {
    lock.withLock {
      if hasFiredTurnCompletion { return state.completedInterim }
      return state.firstInterim > 0 ? state.firstInterim : nil
    }
  }
  var lastSettlePath: String? { lock.withLock { state.path } }
  var commitWritesComplete = false
  var commitWritesCompletedAt: Double = 0
  // Connection replacement preserves a turn still in flight. Only startNewTurn resets this state.
  private struct State {
    var token = UUID()
    var started = 0.0
    var changed = false, sent = false, emptyFinal = false
    var lastSend, firstMessage, final, complete: Double?
    var firstToken = 0.0, firstInterim = 0.0
    var completedInterim, postToken, postFinal: Double?
    var completedUsage: LiveTokenUsage?
    var completedToken: UUID?
    var path: String?
    var serverComplete = false, commitRequested = false
    var speech = LiveSpeechTracker()
    var sentSpeechPosition = 0
    var holdPosition: Int?
    var segmentEnded = false, holdComplete = false, awaitsFinal = false
  }
  private var state = State()
  var isCommitting = false
  private var terminalWriteStarted = false
  private var acceptsPostCommitLocked: Bool {
    isCommitting && (terminalWriteStarted || commitWritesComplete)
  }
  var hasFiredTurnCompletion = false
  var turnCompletion: Completion?
  var onLiveTextUpdate: ((String) -> Void)?
  var onAuthRejected: (() -> Void)?
  var onSetupRejected: (() -> Void)?
  var onTrailingUsageUpdate:
    ((_ turnToken: UUID, _ inputTokens: Int?, _ outputTokens: Int?) -> Void)?
  var onConnectionEvent: ((_ kind: String, _ turnOpen: Bool, _ socketAgeS: Double?) -> Void)?
  private let smartTranscription: Bool
  let languageCodes: [String]
  private let customVocabulary: [String]
  private let vadMode: String
  private let vadSilenceMs: Int
  let endpointAligned: Bool
  private var usesManualActivity: Bool { !dedicated || vadMode == "manual" }
  private var usesHybridVad: Bool { dedicated && vadMode == "hybrid" }
  private var expectsFinalAfterCommit: Bool { usesManualActivity || usesHybridVad }
  private var usesSmartSessionContext: Bool { dedicated && smartTranscription }
  private static let settleMinPostCommitWait: Double = 0.35
  private static let settleFinalGrace: Double = 0.15
  private static let settleInitialWaitWithoutTokens: Double = 0.90
  private static let settleMaxWait: Double = 2.20
  private static let settleTimerCushion: Double = 0.01
  private static let maxAuthRejections = 3
  private static let maxSetupRejections = 2
  private var settleWorkItem: DispatchWorkItem?
  private var settleMaxWorkItem: DispatchWorkItem?
  private var reconnectWorkItem: DispatchWorkItem?
  var hasPendingReconnect: Bool { reconnectWorkItem != nil }
  private var reconnectAttempts = 0
  private var authRejectionCount = 0
  private var lastCloseIndicatedRejection = false
  private var lastCloseReasonCategory: String?
  private var lastCloseCode: Int?
  private var setupRejectionCount = 0
  private var setupErrorReceived = false
  private var vocabularyOmitted = false
  private static let activityStartFrame = #"{"realtimeInput":{"activityStart":{}}}"#
  private static let activityEndFrame = #"{"realtimeInput":{"activityEnd":{}}}"#
  private static let audioStreamEndFrame = #"{"realtimeInput":{"audioStreamEnd":true}}"#
  private static let turnCompleteFrame = #"{"clientContent":{"turnComplete":true}}"#
  private static let audioChunkJSONPrefixBytes = Array(
    "{\"realtimeInput\":{\"audio\":{\"mimeType\":\"audio/pcm;rate=16000\",\"data\":\"".utf8)
  private static let audioChunkJSONSuffixBytes = Array("\"}}}".utf8)
  private static let base64Alphabet: [UInt8] = Array(
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
  private static let sessionBoundaryPunctuation: Set<Character> = [
    ".", "!", "?", ",", ";", ":", "\u{2026}", "\u{0964}",
  ]
  init(
    apiKey: String, model: String = ModelCatalog.defaultLiveModel, smartTranscription: Bool = true,
    languageCodes: [String] = ["en-IN", "hi-IN", "mr-IN"], customVocabulary: [String] = [],
    vadMode: String = "manual", vadSilenceMs: Int = 1500, endpointAligned: Bool = true
  ) {
    dedicated = ModelCapabilities.isDedicatedSTT(model)
    (self.apiKey, self.model, self.smartTranscription) = (apiKey, model, smartTranscription)
    (self.languageCodes, self.customVocabulary) = (languageCodes, customVocabulary)
    (self.vadMode, self.vadSilenceMs, self.endpointAligned) = (
      vadMode, vadSilenceMs, endpointAligned
    )
    super.init()
    let config = URLSessionConfiguration.default
    config.waitsForConnectivity = true
    config.timeoutIntervalForRequest = Self.handshakeTimeoutSeconds
    self.urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
  }
  private var ageLocked: Double? { sessionEstablishedAt > 0 ? uptime - sessionEstablishedAt : nil }
  private var uptime: Double { ProcessInfo.processInfo.systemUptime }
  private func after(
    _ delay: Double, on queue: DispatchQueue? = nil, _ action: @escaping (GeminiLiveClient) -> Void
  ) -> DispatchWorkItem {
    let item = DispatchWorkItem { [weak self] in if let self { action(self) } }
    (queue ?? settleQueue).asyncAfter(deadline: .now() + max(0, delay), execute: item)
    return item
  }
  // MARK: Connection lifecycle
  func connect(
    onlyWhenIdle: Bool = false, expectedConnection: UInt64? = nil, reason: String = "reconnect"
  ) {
    guard !apiKey.isEmpty else { return }
    func allowed() -> Bool {
      guard !isShutDown else { return false }
      if let expectedConnection, expectedConnection != connectionID || !reconnectEnabled {
        return false
      }
      if onlyWhenIdle && turnOpen && readyState {
        rotateWhenIdle = true
        return false
      }
      return true
    }
    lock.lock()
    guard allowed() else { return lock.unlock() }
    var discarded: Socket?
    let task: Socket
    let candidate = reason == "turn_reset" ? takeStandbyLocked() : nil
    let promoted = candidate.flatMap { $0.canReplacePrimary(at: uptime) ? $0 : nil }
    let fresh = promoted?.ready == true
    if let promoted {
      task = promoted.task
      sessionEstablishedAt = promoted.establishedAt
      lastSocketActivityAt = promoted.lastActivityAt
      wakingFromPark = !fresh
      if fresh { reconnectAttempts = 0 }
    } else {
      discarded = candidate?.task
      lock.unlock()
      discarded?.cancel(with: .goingAway, reason: nil)
      guard GeminiEndpoint.isValidModelID(model) else {
        lock.withLock { (reconnectEnabled, parked) = (false, false) }
        Log.error("WS", "The live model ID is not valid; not connecting. Check it in Settings.")
        onSetupRejected?()
        return
      }
      guard let created = makeWebSocketTask() else { return }
      lock.lock()
      guard allowed() else {
        lock.unlock()
        return cancelDiscardedTask(created)
      }
      task = created
      discarded = takeStandbyLocked()?.task
      sessionEstablishedAt = 0
      if parked { wakingFromPark = true }
    }
    cancelConnectionTimersLocked()
    let (old, previous, open) = (webSocketTask, connectionID, turnOpen)
    let retire = reason == "turn_reset" && readyState && state.completedToken != nil
    var evictedRetired: [Socket] = []
    if retire, let old, let token = state.completedToken {
      evictedRetired = retiredSessions.values.map(\.task)
      retiredSessions.removeAll()
      retiredSessions[previous] = .init(task: old, turnToken: token, usageMeter: usageMeter)
    }
    state.completedToken = nil
    (lastCloseIndicatedRejection, setupErrorReceived) = (false, false)
    (lastCloseReasonCategory, lastCloseCode) = (nil, nil)
    if expectedConnection == nil {
      (authRejectionCount, setupRejectionCount, vocabularyOmitted) = (0, 0, false)
    }
    (reconnectEnabled, parked, rotateWhenIdle) = (true, false, false)
    connectionID &+= 1
    let epoch = connectionID
    (webSocketTask, readyState, connectedState) = (task, fresh, fresh)
    if open { state.changed = true }
    if open && state.sent { markGapLocked() }
    resetSessionContextLocked()
    pendingConnectReason = reason
    if fresh {
      usageMeter.startSession()
      armSessionLocked(epoch)
    }
    lock.unlock()
    for task in evictedRetired { cancelDiscardedTask(task) }
    discarded?.cancel(with: .goingAway, reason: nil)
    if retire, old != nil {
      settleQueue.asyncAfter(deadline: .now() + Self.retiredUsageGraceSeconds) { [weak self] in
        self?.expireRetiredSession(epoch: previous)
      }
    } else {
      old?.cancel(with: .goingAway, reason: nil)
    }
    if fresh {
      pumpWrites()
      Log.info("WS", "Live session ready (\(reason), \(model), standby=true)")
    } else if promoted != nil {
      Log.debug("WS", "Adopted the standby handshake already in flight (\(model)).")
    } else {
      Log.debug("WS", "Connecting to Gemini Live WebSockets (\(model), reason=\(reason))...")
      func isOwned() -> Bool { lock.withLock { ownedEpochLocked(of: task) != nil } }
      guard isOwned() else { return cancelDiscardedTask(task) }
      openSocket(task, epoch)
      if !isOwned() { cancelDiscardedTask(task) }
    }
    let kind =
      ["startup", "rotation", "wake", "turn_reset"].contains(reason) ? reason : "reconnect"
    onConnectionEvent?("connect_\(kind)", open, nil)
  }
  private func cancelDiscardedTask(_ task: Socket) {
    task.cancel(with: .goingAway, reason: nil)
    if task.state == .suspended { task.cancel() }
  }
  private func openSocket(_ task: Socket, _ epoch: UInt64) {
    if let connectTransport { return connectTransport(task, epoch) }
    task.resume()
    sendSetupMessage(task: task, epoch: epoch)
    listenForMessages(task: task, epoch: epoch)
  }
  private func makeWebSocketTask() -> Socket? {
    var request = URLRequest(url: GeminiEndpoint.bidiGenerateContentURL)
    request.timeoutInterval = Self.handshakeTimeoutSeconds
    request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
    taskCreationLock.lock()
    defer { taskCreationLock.unlock() }
    guard !lock.withLock({ isShutDown }) else { return nil }
    return urlSession.webSocketTask(with: request)
  }
  // MARK: Standby SMART session
  private func maybePreconnectStandby() {
    guard usesSmartSessionContext, !apiKey.isEmpty, GeminiEndpoint.isValidModelID(model) else {
      return
    }
    func eligible() -> Bool {
      !isShutDown && !parked && reconnectEnabled && readyState && (turnOpen || isCommitting)
        && standby == nil && authRejectionCount == 0 && setupRejectionCount == 0
        // A retired socket still collects usage. Waiting for it keeps at most two sockets open.
        && retiredSessions.isEmpty
    }
    guard lock.withLock(eligible), let task = makeWebSocketTask() else { return }
    let id: UInt64? = lock.withLock {
      guard eligible() else { return nil }
      nextStandbyID &+= 1
      let id = Self.standbyEpochBit | nextStandbyID
      standby = StandbySession(id: id, task: task, dialedAt: uptime)
      return id
    }
    // A shutdown, park or disconnect may already have released the task, while a turn reset may
    // have made it the primary socket, which still has to be opened here.
    func isOwned() -> Bool { lock.withLock { ownedEpochLocked(of: task) != nil } }
    guard let id, isOwned() else { return cancelDiscardedTask(task) }
    openSocket(task, id)
    // A release during the open can cancel before resume(), which does not end the task.
    if !isOwned() { cancelDiscardedTask(task) }
  }
  private func takeStandbyLocked() -> StandbySession? {
    defer { standby = nil }
    standby?.rotationWorkItem?.cancel()
    standby?.idleParkWorkItem?.cancel()
    return standby
  }
  private func discardStandby(id: UInt64, because reason: String) {
    let task = lock.withLock { standby?.id == id ? takeStandbyLocked()?.task : nil }
    closeStandby(task, because: reason)
  }
  private func closeStandby(_ task: Socket?, because reason: String) {
    guard let task else { return }
    Log.debug("WS", "Standby session closed: \(reason)")
    task.cancel(with: .goingAway, reason: nil)
  }
  func wakeIfParked(reason: String = "wake") {
    let target: UInt64? = lock.withLock { (parked && reconnectEnabled) ? connectionID : nil }
    if let epoch = target { connect(expectedConnection: epoch, reason: reason) }
  }
  func expireRetiredSession(epoch: UInt64) {
    let session = lock.withLock { retiredSessions.removeValue(forKey: epoch) }
    session?.task.cancel(with: .goingAway, reason: nil)
    maybePreconnectStandby()
  }
  private func resetSessionContextLocked() {
    (sessionUsedBySmartTurn, sessionCommittedTranscript, turnLastCumulativeServerFinal) = (
      false, "", nil
    )
  }
  func setupPayload() -> [String: Any] {
    let customVocabulary = lock.withLock { vocabularyOmitted ? [] : self.customVocabulary }
    if dedicated {
      let transcriptionConfig = GeminiRestClient.transcriptionConfig(
        smartTranscription, languageCodes, customVocabulary)
      var setup: [String: Any] = [
        "model": "models/\(model)", "generationConfig": ["responseModalities": ["TEXT"]],
        "inputAudioTranscription": transcriptionConfig,
      ]
      switch vadMode {
      case "manual":
        setup["realtimeInputConfig"] = ["automaticActivityDetection": ["disabled": true]]
      case "tuned":
        setup["realtimeInputConfig"] = [
          "automaticActivityDetection": [
            "disabled": false, "startOfSpeechSensitivity": "START_SENSITIVITY_HIGH",
            "endOfSpeechSensitivity": "END_SENSITIVITY_LOW", "silenceDurationMs": vadSilenceMs,
          ], "turnCoverage": "TURN_INCLUDES_ALL_INPUT",
        ]
      default: break
      }
      return ["setup": setup]
    }
    var instruction = """
      You are an ultra-fast, high-precision voice dictation engine.
      Transcribe the user's spoken words verbatim and polish into clean written prose.
      Rules:
      1. Output ONLY the exact transcribed words with proper grammar, punctuation, and capitalization.
      2. Remove speech disfluencies (um, uh, like, you know, stuttering, repeated words).
      3. Never converse, reply to questions, add commentary, or say things like "I understand", "Sure", or "Here is...".
      4. Never wrap text in quotation marks or code fences unless explicitly dictating code.
      5. If the audio is silent or unintelligible, output nothing.
      """
    if !languageCodes.isEmpty {
      instruction += "\nTarget language(s): \(languageCodes.joined(separator: ", "))"
    }
    if !customVocabulary.isEmpty {
      instruction +=
        "\n\nCustom vocabulary and technical terms to recognize accurately: \(customVocabulary.joined(separator: ", "))"
    }
    return [
      "setup": [
        "model": "models/\(model)",
        "generationConfig": [
          "responseModalities": ["AUDIO"], "thinkingConfig": ["thinkingLevel": "MINIMAL"],
        ], "realtimeInputConfig": ["automaticActivityDetection": ["disabled": true]],
        "inputAudioTranscription": [:], "outputAudioTranscription": [:],
        "systemInstruction": ["parts": [["text": instruction]]],
      ]
    ]
  }
  private func sendSetupMessage(task: Socket, epoch: UInt64) {
    guard let jsonData = try? JSONSerialization.data(withJSONObject: setupPayload()),
      let jsonString = String(data: jsonData, encoding: .utf8)
    else {
      Log.error("WS", "Failed to serialize setup message.")
      return discardStandby(id: epoch, because: "setup not serialized")
    }
    task.send(.string(jsonString)) { [weak self] error in
      guard let error, let self else { return }
      self.connectionFailed(epoch: epoch, error: error, task: task)
    }
  }
  // MARK: Failure & close handling
  /// `task` names the failed socket when its epoch can be out of date. See `ownedEpochLocked`.
  func connectionFailed(
    epoch: UInt64, error: Error, reason: String = "error", task failedTask: Socket? = nil
  ) {
    lock.lock()
    let epoch = failedTask.flatMap(ownedEpochLocked(of:)) ?? epoch
    if epoch & Self.standbyEpochBit != 0 {
      let closed = standby?.id == epoch ? takeStandbyLocked()?.task : nil
      lock.unlock()
      let nsError = error as NSError
      return closeStandby(closed, because: "error=\(nsError.domain)/\(nsError.code)")
    }
    guard epoch == connectionID, epoch != failedConnectionID, !(parked && webSocketTask == nil)
    else {
      retiredSessions[epoch] = nil
      return lock.unlock()
    }
    failedConnectionID = epoch
    let turnOpenAtFailure = turnOpen
    let socketAgeS = ageLocked
    let task = webSocketTask
    let status = (task?.response as? HTTPURLResponse)?.statusCode
    let closeCode = task?.closeCode.rawValue ?? 0
    if lastCloseReasonCategory == nil, let closeReason = task?.closeReason {
      recordCloseLocked(code: closeCode, reason: closeReason)
    }
    let closeCategory = lastCloseReasonCategory
    let authRejected = [400, 401, 403].contains(status ?? 0) || lastCloseIndicatedRejection
    if authRejected || status != nil {
      authRejectionCount = authRejected ? authRejectionCount + 1 : 0
    }
    let stopForKey = authRejectionCount >= Self.maxAuthRejections
    let setupRejected =
      !authRejected && isSetupRejectionLocked(closeCode: lastCloseCode ?? closeCode)
    if setupRejected { setupRejectionCount += 1 }
    let stopForSetup = setupRejected && setupRejectionCount >= Self.maxSetupRejections
    let retrySetup = setupRejected && !stopForSetup
    let retryWithoutVocabulary = retrySetup && !customVocabulary.isEmpty && !vocabularyOmitted
    if retryWithoutVocabulary { vocabularyOmitted = true }
    if stopForKey || stopForSetup { reconnectEnabled = false }
    (state.changed, readyState, connectedState) = (true, false, false)
    let audioLost = state.sent || isCommitting || stopForKey || stopForSetup
    if turnOpen && (audioLost || (state.commitRequested && !retrySetup)) { markGapLocked() }
    let completion = hasFiredTurnCompletion ? nil : turnCompletion
    turnCompletion = nil
    if completion != nil {
      (hasFiredTurnCompletion, isCommitting, terminalWriteStarted) = (true, false, false)
    }
    webSocketTask = nil
    let discardedStandby = takeStandbyLocked()?.task
    cancelConnectionTimersLocked()
    if !retrySetup { wakingFromPark = false }
    let park = !turnOpen && !isCommitting && reconnectEnabled && !authRejected && !setupRejected
    if park { enterParkedLocked() }
    lock.unlock()
    task?.cancel(with: .goingAway, reason: nil)
    discardedStandby?.cancel(with: .goingAway, reason: nil)
    let kind = reason == "context_mismatch" ? "lost_context_mismatch" : "lost_error"
    Log.info(
      "WS",
      Self.lossDescription(
        kind: kind, closeCode: closeCode, closeCategory: closeCategory, error: error,
        socketAgeS: socketAgeS))
    onConnectionEvent?(kind, turnOpenAtFailure, socketAgeS)
    completion?(.failure(error))
    if stopForKey {
      Log.error("WS", "API key rejected; not reconnecting.")
      onAuthRejected?()
    } else if stopForSetup {
      Log.error(
        "WS",
        "Live session setup rejected \(Self.maxSetupRejections) times; not reconnecting. Check the "
          + "live model, languages and vocabulary in Settings.")
      onSetupRejected?()
    } else if retrySetup {
      Log.warn(
        "WS",
        retryWithoutVocabulary
          ? "Live session setup rejected; retrying once without custom vocabulary."
          : "Live session setup rejected; retrying once.")
      connect(expectedConnection: epoch, reason: "reconnect")
    } else if park {
      Log.debug("WS", "Idle live session ended; parked until the next dictation.")
    } else {
      scheduleReconnect(epoch: epoch)
    }
  }
  private func isSetupRejectionLocked(closeCode: Int) -> Bool {
    guard sessionEstablishedAt == 0, reconnectEnabled else { return false }
    if let category = lastCloseReasonCategory, category != "none", category != "other" {
      return false
    }
    return closeCode == Socket.CloseCode.invalidFramePayloadData.rawValue
      || closeCode == Socket.CloseCode.policyViolation.rawValue || setupErrorReceived
  }
  private func enterParkedLocked() {
    (parked, wakingFromPark, rotateWhenIdle) = (true, false, false)
    (webSocketTask, readyState, connectedState) = (nil, false, false)
    (sessionEstablishedAt, reconnectAttempts) = (0, 0)
    cancelConnectionTimersLocked()
    resetSessionContextLocked()
  }
  private func cancelConnectionTimersLocked() {
    reconnectWorkItem?.cancel()
    sessionRotationWorkItem?.cancel()
    idleParkWorkItem?.cancel()
    (reconnectWorkItem, sessionRotationWorkItem, idleParkWorkItem) = (nil, nil, nil)
  }
  static func lossDescription(
    kind: String, closeCode: Int, closeCategory: String?, error: Error, socketAgeS: Double?
  ) -> String {
    let nsError = error as NSError
    let age = socketAgeS.map { String(format: "%.1fs", $0) } ?? "-"
    return "connection lost kind=\(kind) close=\(closeCode) "
      + "closeReason=\(closeCategory ?? "-") error=\(nsError.domain)/\(nsError.code) age=\(age)"
  }
  static func closeReasonCategory(_ reason: String) -> String {
    let text = reason.lowercased()
    func matches(_ terms: String...) -> Bool { terms.contains { text.contains($0) } }
    if text.isEmpty { return "none" }
    // Service trouble first: a rate limit that names the API key does not reject the key.
    if matches("quota", "rate limit", "resource_exhausted", "resource exhausted") { return "quota" }
    if text == "internal"
      || matches("unavailable", "overloaded", "internal error", "internal server")
    {
      return "transient"
    }
    if matches("api key", "api_key", "unauthenticated") { return "key" }
    if text.contains("inactiv") { return "inactivity" }
    return matches("deadline", "timeout", "timed out", "idle") ? "timeout" : "other"
  }
  func urlSession(
    _ session: URLSession, webSocketTask: Socket, didCloseWith closeCode: Socket.CloseCode,
    reason: Data?
  ) {
    lock.lock()
    let current = webSocketTask === self.webSocketTask
    let closedStandby = standby?.task === webSocketTask ? takeStandbyLocked()?.task : nil
    if current { recordCloseLocked(code: closeCode.rawValue, reason: reason) }
    let category = lastCloseReasonCategory ?? "none"
    lock.unlock()
    if current { Log.info("WS", "close frame code=\(closeCode.rawValue) reason=\(category)") }
    closeStandby(closedStandby, because: "close frame code=\(closeCode.rawValue)")
  }
  private func recordCloseLocked(code: Int, reason: Data?) {
    let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    lastCloseCode = code
    let category = Self.closeReasonCategory(text)
    lastCloseReasonCategory = category
    lastCloseIndicatedRejection = category == "key"
  }
  // MARK: Receiving & lenient decoding
  /// The epoch `task` serves now, or nil once the client has let go of it. A standby keeps its
  /// socket but changes epoch when promoted, so resolve and act under one hold of `lock`.
  private func ownedEpochLocked(of task: Socket) -> UInt64? {
    if webSocketTask === task { return connectionID }
    if let standby, standby.task === task { return standby.id }
    return retiredSessions.first { $0.value.task === task }?.key
  }
  private func listenForMessages(task: Socket, epoch: UInt64) {
    task.receive { [weak self] result in
      guard let self else { return }
      switch result {
      case .success(let message):
        self.handleIncomingMessage(message, epoch: epoch, task: task)
        if let next = self.lock.withLock({ self.ownedEpochLocked(of: task) }) {
          self.listenForMessages(task: task, epoch: next)
        }
      case .failure(let error): self.connectionFailed(epoch: epoch, error: error, task: task)
      }
    }
  }
  /// Returns the socket to close when the service has given up on this standby.
  private func applyStandbyLocked(_ decoded: LiveServerMessage, id: UInt64) -> Socket? {
    guard var session = standby, session.id == id else { return nil }
    if decoded.error != nil || decoded.hasGoAway { return takeStandbyLocked()?.task }
    session.lastActivityAt = uptime
    if decoded.hasSetupComplete {
      session.ready = true
      session.establishedAt = session.lastActivityAt
      session.rotationWorkItem?.cancel()
      session.rotationWorkItem = after(Self.sessionRotationSeconds) {
        $0.discardStandby(id: id, because: "session age limit")
      }
    }
    if session.ready {
      session.idleParkWorkItem?.cancel()
      session.idleParkWorkItem = after(Self.idleParkSeconds) {
        $0.discardStandby(id: id, because: "idle limit")
      }
    }
    standby = session
    return nil
  }
  /// `task` names the receiving socket when its epoch can be out of date. See `ownedEpochLocked`.
  func handleIncomingMessage(_ message: Socket.Message, epoch: UInt64, task: Socket? = nil) {
    let data: Data
    switch message {
    case .string(let str): data = Data(str.utf8)
    case .data(let bytes): data = bytes
    @unknown default: return
    }
    guard let decoded = try? JSONDecoder().decode(LiveServerMessage.self, from: data) else {
      return
    }
    var park = false
    var complete = false
    var mismatch = false
    var update: (elapsed: Double, text: String)?
    var delay: Double?
    var trailingUsage: (token: UUID, usage: LiveTokenUsage)?
    lock.lock()
    let epoch = task.flatMap(ownedEpochLocked(of:)) ?? epoch
    if epoch & Self.standbyEpochBit != 0 {
      let closed = applyStandbyLocked(decoded, id: epoch)
      lock.unlock()
      let detail = decoded.error.map { "error=\($0.category)" }
      return closeStandby(closed, because: detail ?? "goAway")
    }
    guard epoch == connectionID, epoch != failedConnectionID, !parked else {
      if var session = retiredSessions[epoch], let usage = decoded.usageMetadata {
        let before = session.usageMeter.turnUsage
        session.usageMeter.record(usage)
        retiredSessions[epoch] = session
        if let after = session.usageMeter.turnUsage, after != before {
          if session.turnToken == state.token, hasFiredTurnCompletion {
            state.completedUsage = after
          }
          trailingUsage = (session.turnToken, after)
        }
      }
      lock.unlock()
      if let trailing = trailingUsage { reportTrailingUsage(trailing) }
      return
    }
    let messageTurn = turnID
    let reason = pendingConnectReason
    lastSocketActivityAt = uptime
    if isCommitting, state.firstMessage == nil {
      state.firstMessage = (lastSocketActivityAt - turnCommitTime) * 1000.0
    }
    if let error = decoded.error {
      let category = error.category
      lastCloseReasonCategory = category
      if category == "key" { lastCloseIndicatedRejection = true }
      if !error.isTransient, sessionEstablishedAt == 0 { setupErrorReceived = true }
    }
    if let usage = decoded.usageMetadata {
      usageMeter.record(usage)
      if hasFiredTurnCompletion, let refreshed = usageMeter.turnUsage,
        refreshed != state.completedUsage
      {
        state.completedUsage = refreshed
        trailingUsage = state.completedToken.map { ($0, refreshed) }
      }
    }
    let afterCompletion = state.serverComplete || hasFiredTurnCompletion
    let perTurn = usageMeter.countsArePerTurn
    if usesSmartSessionContext, let content = decoded.serverContent,
      content.inputTranscription?.nonWhitespace != nil
        || content.inputAudioTranscription?.nonWhitespace != nil
    {
      sessionUsedBySmartTurn = true
    }
    if decoded.hasSetupComplete {
      (connectedState, readyState, wakingFromPark) = (true, true, false)
      (reconnectAttempts, authRejectionCount, setupRejectionCount) = (0, 0, 0)
      (lastCloseIndicatedRejection, lastCloseReasonCategory) = (false, nil)
      sessionEstablishedAt = uptime
      armSessionLocked(epoch)
      usageMeter.startSession()
      resetSessionContextLocked()
    } else if decoded.hasGoAway {
      rotateWhenIdle = true
      park = !turnOpen && !isCommitting
    } else if turnOpen, let serverContent = decoded.serverContent {
      let change = applyLocked(serverContent)
      let postCommit = acceptsPostCommitLocked
      if change == .mismatch {
        markGapLocked()
        mismatch = true
      } else if change != .ignored {
        let text = effectiveTranscriptLocked()
        let (now, final) = (uptime, change == .final)
        let elapsed = turnCommitTime > 0 ? (now - turnCommitTime) * 1000 : 0
        if usesHybridVad {
          if !isCommitting {
            state.holdPosition = final ? state.speech.position : nil
            state.holdComplete = false
            if final { state.awaitsFinal = false }
          } else if !postCommit {
            state.holdPosition = nil
            if final {
              state.awaitsFinal = state.speech.hasSpeech(after: state.sentSpeechPosition)
              state.holdComplete = !state.awaitsFinal
            } else {
              state.awaitsFinal = true
              state.holdComplete = false
            }
          } else {
            state.holdComplete = false
            if final { state.awaitsFinal = false }
          }
        }
        if postCommit {
          state.postToken = now
          state.final = elapsed
          // Interim text behind committed text or a final starts a segment still owed its final.
          if usesHybridVad, change == .interim,
            !committedTranscript.isEmpty || state.postFinal != nil
          {
            state.awaitsFinal = true
          }
          if change != .model { state.postFinal = final ? now : nil }
          delay =
            final
            ? Self.settleFinalGrace
            : max(quietWindow, Self.settleMinPostCommitWait - (now - turnCommitTime))
        }
        if !text.isEmpty {
          if currentTurnText.isEmpty, state.firstToken == 0 { state.firstToken = elapsed }
          if state.firstInterim == 0, state.started > 0 {
            state.firstInterim = (now - state.started) * 1000
          }
        }
        currentTurnText = text
        update = (elapsed, text)
      }
      let answersCommit = !usesHybridVad || state.postFinal != nil
      if serverContent.turnComplete, !answersCommit { state.segmentEnded = true }
      if (serverContent.turnComplete || serverContent.generationComplete) && postCommit
        && !turnHasAudioGap && !hasFiredTurnCompletion && answersCommit
      {
        state.serverComplete = true
        state.complete = (uptime - turnCommitTime) * 1000.0
      }
      complete = state.serverComplete && commitWritesComplete
    }
    lock.unlock()
    if let usage = decoded.usageMetadata {
      Log.debug(
        "WS",
        "usageMetadata keys=[\(usage.keys.joined(separator: ","))] "
          + "prompt=\(usage.promptTokenCount.map(String.init) ?? "none") "
          + "response=\(usage.outputCount.map(String.init) ?? "none") "
          + "afterTurnComplete=\(afterCompletion) perTurnCounts=\(perTurn)")
    }
    if let trailingUsage { reportTrailingUsage(trailingUsage) }
    if decoded.error != nil {
      connectionFailed(epoch: epoch, error: Self.failure("Live API rejected the request.", -3))
    }
    if mismatch {
      Log.warn("WS", "SMART session context mismatch; using backup transcription.")
      connectionFailed(
        epoch: epoch, error: Self.failure("Live session mixed in text from an earlier turn."),
        reason: "context_mismatch")
    }
    if decoded.hasSetupComplete {
      pumpWrites()
      Log.info("WS", "Live session ready (\(reason), \(model))")
    }
    if park {
      Log.info("WS", "Server asked for a new session while idle; parking.")
      closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch)
    }
    if let update {
      onLiveTextUpdate?(update.text)
      Log.meter(
        "[STREAM] \(update.text.count) characters received in \(String(format: "%.0f", update.elapsed)) ms"
      )
    }
    if complete { completeServerTurnIfReady(turn: messageTurn) }
    if let delay {
      lock.withLock {
        if turnID == messageTurn, acceptsPostCommitLocked, !hasFiredTurnCompletion {
          scheduleSettleLocked(messageTurn, delay)
        }
      }
    }
  }
  private func reportTrailingUsage(_ trailing: (token: UUID, usage: LiveTokenUsage)) {
    Log.debug("WS", "usageMetadata arrived after its turn completed.")
    onTrailingUsageUpdate?(trailing.token, trailing.usage.inputTokens, trailing.usage.outputTokens)
  }
  // MARK: SMART session context & transcript merging
  private enum Change { case ignored, interim, final, model, mismatch }
  private func applyLocked(_ content: LiveServerContent) -> Change {
    // An audio-only modelTurn joins to "", not nil, and its words arrive as outputTranscription.
    let modelText = content.modelTurn?.parts.compactMap(\.text).joined() ?? ""
    let modelDelta = modelText.isEmpty ? content.outputTranscription?.text ?? "" : modelText
    if !modelDelta.isEmpty {
      state.emptyFinal = false
      modelTranscript += modelDelta
    }
    var inputChange: Change = .ignored
    let primary = content.inputTranscription
    let interim = content.interimInputTranscription?.nonWhitespace
    if usesSmartSessionContext, !turnHasAudioGap, let primary, (primary.text ?? "").isEmpty {
      clearTextLocked()
      turnLastCumulativeServerFinal = ""
      state.emptyFinal = interim == nil
      if let interim {
        interimTranscript = interim.raw
        inputChange = .interim
      } else {
        inputChange = .final
      }
    } else if let final = primary?.nonWhitespace
      ?? (interim == nil ? content.inputAudioTranscription?.nonWhitespace : nil)
    {
      state.emptyFinal = false
      var text = final.raw
      if usesSmartSessionContext {
        if !sessionCommittedTranscript.isEmpty {
          guard !turnHasAudioGap else { return .ignored }
          turnLastCumulativeServerFinal = final.trimmed
          guard
            let suffix = Self.strippingSessionPrefix(
              final.trimmed, committed: sessionCommittedTranscript)
          else { return .mismatch }
          guard !suffix.isEmpty else {
            clearTextLocked()
            (state.postFinal, state.holdPosition, state.holdComplete) = (nil, nil, false)
            return .ignored
          }
          text = suffix
        } else {
          turnLastCumulativeServerFinal = final.trimmed
        }
        if state.segmentEnded
          || (!committedTranscript.isEmpty
            && Self.strippingSessionPrefix(text, committed: committedTranscript) != nil)
        {
          (state.segmentEnded, committedTranscript, interimTranscript) = (false, text, "")
          inputChange = .final
        } else {
          applyFinalTranscription(text)
          inputChange = .final
        }
      } else {
        applyFinalTranscription(text)
        inputChange = .final
      }
    } else if let interim {
      state.emptyFinal = false
      applyInterimTranscription(interim.raw)
      inputChange = .interim
    }
    if !dedicated {
      if !modelDelta.isEmpty { return .model }
      if inputChange != .ignored && modelTranscript.isEmpty { return inputChange }
      return .ignored
    }
    if inputChange != .ignored { return inputChange }
    return !modelDelta.isEmpty ? .model : .ignored
  }
  static func strippingSessionPrefix(_ incoming: String, committed: String) -> String? {
    var text = incoming.trimmingCharacters(in: .whitespacesAndNewlines)[...]
    var prior = committed.trimmingCharacters(in: .whitespacesAndNewlines)[...]
    while let last = prior.last, last.isWhitespace || sessionBoundaryPunctuation.contains(last) {
      prior.removeLast()
    }
    guard !prior.isEmpty else { return nil }
    while let char = prior.popFirst() {
      guard let next = text.popFirst() else { return nil }
      if char.isWhitespace && next.isWhitespace {
        prior = prior.drop(while: \.isWhitespace)
        text = text.drop(while: \.isWhitespace)
      } else if char != next {
        return nil
      }
    }
    text = text.drop(while: sessionBoundaryPunctuation.contains)
    guard text.first?.isWhitespace != false else { return nil }
    while !text.isEmpty {
      text = text.drop(while: \.isWhitespace)
      let rest = text.drop(while: sessionBoundaryPunctuation.contains)
      guard rest.first?.isWhitespace != false else { break }
      text = rest
    }
    return String(text)
  }
  private func clearTextLocked() {
    (currentTurnText, committedTranscript, interimTranscript, modelTranscript) = ("", "", "", "")
  }
  private func effectiveTranscriptLocked() -> String {
    if !dedicated { return !modelTranscript.isEmpty ? modelTranscript : joined(interimTranscript) }
    let input = joined(interimTranscript)
    return !input.isEmpty ? input : modelTranscript
  }
  private func joined(_ text: String) -> String {
    if committedTranscript.isEmpty { return text }
    if text.isEmpty { return committedTranscript }
    return committedTranscript + separator(before: text) + text
  }
  private func separator(before text: String) -> String {
    committedTranscript.hasSuffix(" ") || committedTranscript.hasSuffix("\n") || text.hasPrefix(" ")
      ? "" : " "
  }
  private func applyInterimTranscription(_ text: String) {
    interimTranscript =
      !committedTranscript.isEmpty && text.hasPrefix(committedTranscript)
      ? String(text.dropFirst(committedTranscript.count)) : text
  }
  private func applyFinalTranscription(_ text: String) {
    interimTranscript = ""
    if committedTranscript.isEmpty || text.hasPrefix(committedTranscript) {
      committedTranscript = text
    } else if !committedTranscript.hasSuffix(text) {
      let overlap = Self.transcriptOverlapLength(committed: committedTranscript, incoming: text)
      let addition = String(text.dropFirst(overlap))
      if !addition.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        committedTranscript += separator(before: addition) + addition
      }
    }
  }
  /// Longest whole-word character overlap between the tail of `committed` and head of `incoming`
  /// within `limit`, computed directly on String slices without loop allocations.
  static func transcriptOverlapLength(committed: String, incoming: String, limit: Int = 200) -> Int
  {
    guard limit > 0 else { return 0 }
    // Use bounded slices and advance indices in place, with no allocation per candidate.
    let tail = committed.suffix(limit)
    let head = incoming.prefix(limit)
    var length = min(tail.count, head.count)
    var i = tail.index(tail.endIndex, offsetBy: -length)
    var j = head.index(head.startIndex, offsetBy: length)
    while length > 0 {
      let start =
        i == tail.startIndex ? i == committed.startIndex : tail[tail.index(before: i)].isWhitespace
      let end =
        j == head.endIndex || head[j].isWhitespace || head[head.index(before: j)].isWhitespace
      if start && end && tail[i...].elementsEqual(head[..<j]) { return length }
      tail.formIndex(after: &i)
      head.formIndex(before: &j)
      length -= 1
    }
    return 0
  }
  // MARK: Turn lifecycle & audio writes
  private var hasResultLocked: Bool { !currentTurnText.isEmpty || state.emptyFinal }
  func startNewTurn(token: UUID = UUID()) {
    if lock.withLock({ turnOpen }) { abandonTurn() }
    wakeIfParked(reason: "turn_reset")
    let (sessionEpoch, resetSession) = lock.withLock {
      (
        connectionID,
        reconnectEnabled && ((usesSmartSessionContext && sessionUsedBySmartTurn) || rotateWhenIdle)
      )
    }
    if resetSession { connect(expectedConnection: sessionEpoch, reason: "turn_reset") }
    lock.lock()
    cancelSettleLocked()
    state = State(
      token: token, started: uptime, changed: resetSession && connectionID != sessionEpoch)
    turnID &+= 1
    discardPendingWritesLocked()
    (turnOpen, turnHasAudioGap, hasFiredTurnCompletion) = (true, false, false)
    (isCommitting, commitWritesComplete, terminalWriteStarted, turnCommitTime) = (
      false, false, false, 0
    )
    (turnCompletion, turnLastCumulativeServerFinal) = (nil, nil)
    clearTextLocked()
    usageMeter.startTurn()
    lock.unlock()
    if usesManualActivity { sendTurnMessage(Self.activityStartFrame) }
    maybePreconnectStandby()
  }
  private func discardPendingWritesLocked() {
    writeDeadline?.cancel()
    writeDeadline = nil
    pendingWrites.removeAll(keepingCapacity: true)
    pendingWriteBytes = 0
  }
  /// Keeps at most one active timer at a time; when earlier writes complete, the timer checks
  /// the new head's `admittedAt` timestamp and reschedules once only if it has not expired.
  private func ensureWriteDeadlineLocked() {
    guard writeDeadline == nil, let first = pendingWrites.first else { return }
    writeDeadlineToken &+= 1
    let token = writeDeadlineToken
    let delay = first.admittedAt + Self.maxPendingWriteAge - uptime
    writeDeadline = after(delay, on: sendQueue) { $0.checkWriteDeadline(token: token) }
  }
  func checkWriteDeadline(token: UInt64) {
    let epoch: UInt64? = lock.withLock {
      guard token == writeDeadlineToken, writeDeadline != nil else { return nil }
      writeDeadline = nil
      guard let first = pendingWrites.first else { return nil }
      guard uptime >= first.admittedAt + Self.maxPendingWriteAge else {
        ensureWriteDeadlineLocked()
        return nil
      }
      markGapLocked()
      return connectionID
    }
    if let epoch { connectionFailed(epoch: epoch, error: Self.backlog) }
  }
  private static func failure(_ message: String, _ code: Int = -4) -> NSError {
    NSError(domain: "Tok", code: code, userInfo: [NSLocalizedDescriptionKey: message])
  }
  private static let gapError = failure("Live connection missed part of the recording.")
  private static let backlog = failure("Live audio delivery exceeded its queue budget.")
  private func markGapLocked() {
    turnHasAudioGap = true
    discardPendingWritesLocked()
  }
  func sendTurnMessage(_ text: String) {
    let write: (Bool, UInt64)? = lock.withLock {
      guard turnOpen, !turnHasAudioGap else { return nil }
      return (admitWritesLocked([text]), connectionID)
    }
    guard let (admitted, epoch) = write else { return }
    if admitted { pumpWrites() } else { connectionFailed(epoch: epoch, error: Self.backlog) }
  }
  private func admitWritesLocked(
    _ frames: [String], isTerminal: Bool = false, speechPosition: Int? = nil
  ) -> Bool {
    let now = uptime
    for text in frames {
      if text.utf8.count > Self.maxPendingWriteBytes - pendingWriteBytes
        || pendingWrites.first.map({ now - $0.admittedAt >= Self.maxPendingWriteAge }) == true
      {
        markGapLocked()
        return false
      }
      nextWriteID &+= 1
      pendingWrites.append(
        PendingWrite(
          id: nextWriteID, text: text, admittedAt: now, isTerminal: isTerminal,
          speechPosition: speechPosition))
      pendingWriteBytes += text.utf8.count
    }
    ensureWriteDeadlineLocked()
    return true
  }
  private func pumpWrites() { sendQueue.async { [weak self] in self?.drainWrites() } }
  /// Sends one frame and waits for its completion. URLSession does not promise the order of
  /// overlapping sends, and activityEnd ahead of the last audio would cut off the final words.
  private func drainWrites() {
    lock.lock()
    guard readyState, turnOpen, !turnHasAudioGap, let task = webSocketTask,
      let write = pendingWrites.first, !write.inFlight
    else { return lock.unlock() }
    pendingWrites[0].inFlight = true
    if write.isTerminal && !terminalWriteStarted { terminalWriteStarted = true }
    state.sent = true
    if usesSmartSessionContext { sessionUsedBySmartTurn = true }
    let (epoch, turn) = (connectionID, turnID)
    lock.unlock()
    writeTransport(task, write.text) { [weak self] error in
      self?.handleWriteCompletion(write: write, turn: turn, epoch: epoch, error: error)
    }
  }
  private func handleWriteCompletion(
    write: PendingWrite, turn: UInt64, epoch: UInt64, error: Error?
  ) {
    lock.lock()
    guard turnID == turn, connectionID == epoch, pendingWrites.first?.id == write.id else {
      return lock.unlock()
    }
    if let error {
      markGapLocked()
      lock.unlock()
      connectionFailed(epoch: epoch, error: error)
      return
    }
    pendingWrites.removeFirst()
    pendingWriteBytes -= write.text.utf8.count
    if let speechPosition = write.speechPosition {
      state.sentSpeechPosition = max(state.sentSpeechPosition, speechPosition)
    }
    lastSocketActivityAt = uptime
    let drained = pendingWrites.isEmpty
    let doneCommitWrites = drained && isCommitting && !commitWritesComplete
    if drained {
      writeDeadline?.cancel()
      writeDeadline = nil
    }
    lock.unlock()
    if !drained { pumpWrites() }
    if doneCommitWrites { finishCommitWrites(turn: turn, epoch: epoch) }
  }
  private static func encodeAudioChunkFrame(_ pcmChunk: Data, into buffer: inout [UInt8]) -> String
  {
    let prefix = audioChunkJSONPrefixBytes
    let suffix = audioChunkJSONSuffixBytes
    let encodedCount = ((pcmChunk.count + 2) / 3) * 4
    let totalCount = prefix.count + encodedCount + suffix.count
    buffer.removeAll(keepingCapacity: true)
    if buffer.capacity < totalCount { buffer.reserveCapacity(totalCount) }
    buffer.append(contentsOf: prefix)
    pcmChunk.withUnsafeBytes { raw in
      let count = raw.count
      let fullTriples = (count / 3) * 3
      var i = 0
      while i < fullTriples {
        let n = (Int(raw[i]) << 16) | (Int(raw[i + 1]) << 8) | Int(raw[i + 2])
        buffer.append(base64Alphabet[(n >> 18) & 0x3F])
        buffer.append(base64Alphabet[(n >> 12) & 0x3F])
        buffer.append(base64Alphabet[(n >> 6) & 0x3F])
        buffer.append(base64Alphabet[n & 0x3F])
        i += 3
      }
      if i < count {
        let pair = i + 1 < count
        let n = (Int(raw[i]) << 8) | (pair ? Int(raw[i + 1]) : 0)
        buffer.append(base64Alphabet[n >> 10])
        buffer.append(base64Alphabet[(n >> 4) & 63])
        buffer.append(pair ? base64Alphabet[(n & 15) << 2] : 0x3D)
        buffer.append(0x3D)
      }
    }
    buffer.append(contentsOf: suffix)
    return String(decoding: buffer, as: UTF8.self)
  }
  static func audioChunkFrame(_ pcmChunk: Data) -> String {
    var buffer: [UInt8] = []
    return encodeAudioChunkFrame(pcmChunk, into: &buffer)
  }
  func sendAudioChunk(_ pcmChunk: Data, frameLevels: [Double]? = nil) {
    let levels: [Double]? =
      usesHybridVad
      ? (frameLevels.map { $0.filter { $0 > -170.0 } } ?? LiveSpeechTracker.levels(pcm: pcmChunk))
      : nil
    let frame = audioEncodeLock.withLock {
      Self.encodeAudioChunkFrame(pcmChunk, into: &audioFrameBuffer)
    }
    let write: (Bool, UInt64)? = lock.withLock {
      guard turnOpen, !turnHasAudioGap else { return nil }
      var speechPosition: Int?
      if let levels {
        state.speech.append(levels)
        speechPosition = state.speech.position
      }
      return (admitWritesLocked([frame], speechPosition: speechPosition), connectionID)
    }
    guard let (admitted, epoch) = write else { return }
    if admitted { pumpWrites() } else { connectionFailed(epoch: epoch, error: Self.backlog) }
  }
  func commitTurn(completion: @escaping Completion) {
    let turn = lock.withLock {
      state.commitRequested = turnOpen
      return turnID
    }
    beginCommit(turn: turn, completion: completion)
  }
  func beginCommit(turn expectedTurn: UInt64, completion: @escaping Completion) {
    let frames = terminalFrames
    lock.lock()
    guard expectedTurn == turnID, canCommitLocked else {
      if expectedTurn == turnID, turnOpen, !canCommitLocked { markGapLocked() }
      lock.unlock()
      return completion(.failure(Self.gapError))
    }
    let expectedEpoch = connectionID
    turnCommitTime = uptime
    (isCommitting, commitWritesComplete, terminalWriteStarted, state.serverComplete) = (
      true, false, false, false
    )
    (state.postToken, state.postFinal) = (nil, nil)
    (turnCompletion, hasFiredTurnCompletion) = (completion, false)
    if let position = state.holdPosition {
      state.awaitsFinal = state.speech.hasSpeech(after: position)
      state.holdComplete = !state.awaitsFinal
    } else if usesHybridVad {
      state.awaitsFinal = !interimTranscript.isEmpty
    }
    let admitted = admitWritesLocked(frames, isTerminal: true)
    lock.unlock()
    guard admitted else { return connectionFailed(epoch: expectedEpoch, error: Self.backlog) }
    // Every mode admits at least one terminal frame. Only its write batch triggers settlement.
    pumpWrites()
    maybePreconnectStandby()
  }
  private var terminalFrames: [String] {
    if usesHybridVad { return [Self.audioStreamEndFrame] }
    let aligned = endpointAligned && dedicated
    var frames: [String] = []
    if !(aligned && usesManualActivity) { frames.append(Self.audioStreamEndFrame) }
    if usesManualActivity { frames.append(Self.activityEndFrame) }
    if !aligned { frames.append(Self.turnCompleteFrame) }
    return frames
  }
  private func finishCommitWrites(turn expectedTurn: UInt64, epoch expectedEpoch: UInt64) {
    lock.lock()
    guard turnID == expectedTurn, connectionID == expectedEpoch, isCommitting,
      !commitWritesComplete, !hasFiredTurnCompletion, !turnHasAudioGap, readyState
    else { return lock.unlock() }
    commitWritesComplete = true
    commitWritesCompletedAt = uptime
    state.lastSend = (commitWritesCompletedAt - turnCommitTime) * 1000.0
    var initialDelay = Self.settleInitialWaitWithoutTokens
    if let final = state.postFinal {
      initialDelay = max(0, Self.settleFinalGrace - (commitWritesCompletedAt - final))
    } else if let token = state.postToken {
      initialDelay = max(
        Self.settleMinPostCommitWait, quietWindow - (commitWritesCompletedAt - token))
    }
    if dedicated {
      scheduleSettleLocked(expectedTurn, initialDelay)
      settleMaxWorkItem?.cancel()
      settleMaxWorkItem = after(Self.settleMaxWait + Self.settleTimerCushion) {
        $0.attemptSettle(turn: expectedTurn)
      }
    }
    lock.unlock()
    settle(expectedTurn, serverOnly: !dedicated)
  }
  private func scheduleSettleLocked(_ turn: UInt64, _ delay: Double) {
    settleWorkItem?.cancel()
    settleWorkItem = after(delay + Self.settleTimerCushion) { $0.attemptSettle(turn: turn) }
  }
  private func cancelSettleLocked() {
    settleWorkItem?.cancel()
    settleMaxWorkItem?.cancel()
    (settleWorkItem, settleMaxWorkItem) = (nil, nil)
  }
  private var quietWindow: Double { expectsFinalAfterCommit ? 0.60 : 0.25 }
  private func settlementRule(_ now: Double) -> String? {
    let elapsed = now - commitWritesCompletedAt
    if let final = state.postFinal {
      if hasResultLocked, now - final >= Self.settleFinalGrace { return "final_grace" }
    } else if let post = state.postToken {
      if !state.awaitsFinal, elapsed >= Self.settleMinPostCommitWait, !currentTurnText.isEmpty,
        now - post >= quietWindow
      {
        return "quiet_window"
      }
    } else if state.holdComplete {
      if hasResultLocked { return "pre_release_final" }
    } else if hasResultLocked, !state.awaitsFinal, elapsed >= Self.settleInitialWaitWithoutTokens {
      return "initial_wait"
    }
    return elapsed >= Self.settleMaxWait ? "timeout" : nil
  }
  func attemptSettle(turn: UInt64) { settle(turn, serverOnly: false) }
  private func completeServerTurnIfReady(turn: UInt64) { settle(turn, serverOnly: true) }
  private func settle(_ turn: UInt64, serverOnly: Bool) {
    lock.lock()
    guard turn == turnID, isCommitting, commitWritesComplete, !hasFiredTurnCompletion else {
      return lock.unlock()
    }
    let epoch = connectionID
    let now = uptime
    let hasResult = hasResultLocked
    let server = state.serverComplete && hasResult
    if serverOnly && (!server || turnHasAudioGap) { return lock.unlock() }
    if turnHasAudioGap {
      lock.unlock()
      return connectionFailed(epoch: epoch, error: Self.gapError)
    }
    guard let path = server ? "server_turn_complete" : settlementRule(now) else {
      return lock.unlock()
    }
    if path == "timeout", state.awaitsFinal {
      lock.unlock()
      return connectionFailed(
        epoch: epoch, error: Self.failure("Live transcription missed the end of the turn."))
    }
    state.completedUsage = usageMeter.turnUsage
    state.completedToken = hasResult ? state.token : nil
    state.completedInterim = state.firstInterim > 0 ? state.firstInterim : nil
    (hasFiredTurnCompletion, isCommitting, terminalWriteStarted, turnOpen) = (
      true, false, false, false
    )
    if !server {
      rotateWhenIdle = true
      discardPendingWritesLocked()
    }
    state.path = path
    cancelSettleLocked()
    if usesSmartSessionContext, hasResult, let cumulative = turnLastCumulativeServerFinal {
      sessionCommittedTranscript = cumulative
    }
    let result: Transcript = (currentTurnText, state.firstToken, (now - turnCommitTime) * 1000)
    let callback = turnCompletion
    let reset = !server || (usesSmartSessionContext && reconnectEnabled)
    let rotate = rotateWhenIdle
    clearTextLocked()
    (turnCompletion, state.firstToken, state.firstInterim) = (nil, 0, 0)
    lock.unlock()
    // Deliver before reconnect. A reentrant key-down sees rotateWhenIdle and replaces the socket.
    callback?(
      hasResult
        ? .success(result) : .failure(Self.failure("No speech recognized before timeout.", -2)))
    if reset {
      settleQueue.async { [weak self] in
        self?.connect(onlyWhenIdle: true, expectedConnection: epoch, reason: "turn_reset")
      }
    } else if rotate {
      scheduleReconnect(epoch: epoch, onlyWhenIdle: true, reason: "rotation")
    }
    Log.endMeter()
  }
  var hasReceivedTokens: Bool { lock.withLock { hasResultLocked || state.firstToken > 0 } }
  // MARK: Timers, parking, and shutdown
  private func armSessionLocked(_ epoch: UInt64) {
    sessionRotationWorkItem?.cancel()
    sessionRotationWorkItem = after(Self.sessionRotationSeconds - (uptime - sessionEstablishedAt)) {
      $0.rotateAgedSession(epoch: epoch)
    }
    scheduleIdleParkLocked(
      epoch: epoch, after: Self.idleParkSeconds - (uptime - lastSocketActivityAt))
  }
  func rotateAgedSession(epoch: UInt64) {
    let idle: Bool? = lock.withLock {
      guard epoch == connectionID else { return nil }
      sessionRotationWorkItem = nil
      let isIdle = !turnOpen && !isCommitting
      if !isIdle { rotateWhenIdle = true }
      return isIdle
    }
    if idle == true {
      closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch)
    }
  }
  private func scheduleIdleParkLocked(epoch: UInt64, after delay: TimeInterval) {
    idleParkWorkItem?.cancel()
    idleParkWorkItem = after(delay) { $0.parkIfIdleTooLong(epoch: epoch) }
  }
  func parkIfIdleTooLong(epoch: UInt64) {
    let shouldClose: Bool = lock.withLock {
      guard epoch == connectionID, readyState else { return false }
      let quiet = uptime - lastSocketActivityAt
      let busy = turnOpen || isCommitting
      if busy || quiet < Self.idleParkSeconds {
        scheduleIdleParkLocked(
          epoch: epoch, after: busy ? Self.idleParkSeconds : Self.idleParkSeconds - quiet)
        return false
      }
      return true
    }
    if shouldClose { closeConnection(parking: true, onlyWhenIdle: true, expectedConnection: epoch) }
  }
  private func scheduleReconnect(
    epoch: UInt64, onlyWhenIdle: Bool = false, reason: String = "reconnect"
  ) {
    lock.withLock {
      guard epoch == connectionID, reconnectEnabled, reconnectWorkItem == nil else { return }
      reconnectAttempts += 1
      let delay = min(10.0, pow(2.0, Double(min(reconnectAttempts, 4))))
      reconnectWorkItem = after(delay) { client in
        client.lock.withLock { if client.connectionID == epoch { client.reconnectWorkItem = nil } }
        client.connect(onlyWhenIdle: onlyWhenIdle, expectedConnection: epoch, reason: reason)
      }
    }
  }
  func abandonTurn() {
    lock.lock()
    let needsRotation =
      turnOpen
      && (state.sent || sessionUsedBySmartTurn || rotateWhenIdle || reconnectWorkItem != nil)
    (turnOpen, turnCompletion, isCommitting, terminalWriteStarted, hasFiredTurnCompletion) = (
      false, nil, false, false, true
    )
    (state.commitRequested, state.completedToken) = (false, nil)
    discardPendingWritesLocked()
    let ownerless = retiredSessions.filter { $0.value.turnToken == state.token }
    for epoch in ownerless.keys { retiredSessions[epoch] = nil }
    cancelSettleLocked()
    let epoch = connectionID
    // A rotation promotes the standby. Without one, the kept primary is enough while idle.
    let idleStandby = needsRotation ? nil : takeStandbyLocked()?.task
    lock.unlock()
    for session in ownerless.values { session.task.cancel(with: .goingAway, reason: nil) }
    closeStandby(idleStandby, because: "turn abandoned")
    if needsRotation { connect(expectedConnection: epoch, reason: "turn_reset") }
  }
  func disconnect() { closeConnection(parking: false) }
  func park() { closeConnection(parking: true, onlyWhenIdle: true) }
  func parkAfterSystemWake() { closeConnection(parking: true, clearingStops: true) }
  private func closeConnection(
    parking: Bool, onlyWhenIdle: Bool = false, clearingStops: Bool = false,
    expectedConnection: UInt64? = nil
  ) {
    lock.lock()
    guard !(parking && isShutDown), !(onlyWhenIdle && (turnOpen || isCommitting)),
      expectedConnection == nil || expectedConnection == connectionID
    else { return lock.unlock() }
    let closed = !reconnectEnabled || (webSocketTask == nil && reconnectWorkItem == nil)
    if onlyWhenIdle && closed {
      let idleStandby = takeStandbyLocked()?.task
      lock.unlock()
      return closeStandby(idleStandby, because: "parked")
    }
    connectionID &+= 1
    let hadConnection = webSocketTask != nil
    let socketAgeS = ageLocked
    let turnOpenAtDisconnect = turnOpen
    if turnOpen || !parking { state.changed = true }
    if clearingStops {
      (reconnectEnabled, authRejectionCount, setupRejectionCount) = (true, 0, 0)
      vocabularyOmitted = false
    }
    cancelSettleLocked()
    var closing = [webSocketTask, takeStandbyLocked()?.task].compactMap { $0 }
    enterParkedLocked()
    if !parking {
      parked = false
      reconnectEnabled = false
      closing += retiredSessions.values.map(\.task)
      retiredSessions.removeAll()
    }
    if turnOpen { turnHasAudioGap = true }
    discardPendingWritesLocked()
    let completion = turnCompletion
    turnCompletion = nil
    isCommitting = false
    terminalWriteStarted = false
    lock.unlock()
    for task in closing { task.cancel(with: .normalClosure, reason: nil) }
    if hadConnection { onConnectionEvent?("closed_by_client", turnOpenAtDisconnect, socketAgeS) }
    completion?(.failure(Self.failure("Live connection closed.")))
  }
  /// Called between turns when settings replace the client. Only sockets of completed turns stay
  /// open, for usage alone, until the owner calls shutdown(). Returns whether any did.
  func retireForUsage() -> Bool {
    lock.lock()
    (isShutDown, reconnectEnabled) = (true, false)
    var unused = [takeStandbyLocked()?.task].compactMap { $0 }
    if let task = webSocketTask {
      if let token = state.completedToken, readyState {
        retiredSessions[connectionID] = .init(task: task, turnToken: token, usageMeter: usageMeter)
      } else {
        unused.append(task)
      }
    }
    state.completedToken = nil
    connectionID &+= 1
    enterParkedLocked()
    parked = false
    let waiting = !retiredSessions.isEmpty
    lock.unlock()
    for task in unused { task.cancel(with: .goingAway, reason: nil) }
    return waiting
  }
  func shutdown() {
    lock.withLock { isShutDown = true }
    disconnect()
    taskCreationLock.withLock { urlSession.invalidateAndCancel() }
  }
}
